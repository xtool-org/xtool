#!/usr/bin/env python3
"""Hosted XCTest / Swift Testing runner over DTX / testmanagerd for xtool.

Supports both iOS 17+ (via CoreDevice UserspaceRsdTunnel and
com.apple.dt.testmanagerd.remote) and iOS 14-16 (via usbmuxd lockdown and
com.apple.testmanagerd.lockdown.secure).
"""

from __future__ import annotations

import asyncio
from contextlib import suppress
from dataclasses import dataclass
import json
import logging
import signal
import socket
import sys
from typing import Any, Optional, cast

from bpylist2 import archiver
from packaging.version import Version

from pymobiledevice3.dtx import NSUUID, NSError
from pymobiledevice3.exceptions import ConnectionTerminatedError
from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.lockdown_service_provider import LockdownServiceProvider
from pymobiledevice3.remote.userspace_tunnel import UserspaceRsdTunnel
from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider as InstrumentsDvtProvider
from pymobiledevice3.services.dvt.testmanaged.dtx_services import (
    ProcessControlService,
    XCTestCaseResult,
    XCTestManager_DaemonConnectionInterface,
    XCUITestListener,
)
from pymobiledevice3.services.dvt.testmanaged.xctest_types import (
    XCTestConfiguration,
    XCTTestIdentifier,
    XCTTestIdentifierSet,
)
from pymobiledevice3.services.dvt.testmanaged.xcuitest import (
    ProcessControlChannel,
    ProxyIdeToDaemonService,
    ProxyIdeToDriverService,
    XCODE_VERSION,
    _TestManagerProvider,
)
from pymobiledevice3.services.house_arrest import HouseArrestService
from pymobiledevice3.services.installation_proxy import InstallationProxyService
from pymobiledevice3.services.mobile_image_mounter import auto_mount
from pymobiledevice3.dtx import NSURL


def emit(event_type: str, **payload: Any) -> None:
    record = {"type": event_type, **payload}
    sys.stdout.write(json.dumps(record, ensure_ascii=False) + "\n")
    sys.stdout.flush()


class StreamingTestListener(XCUITestListener):
    def __init__(self, verbose: bool) -> None:
        self.verbose = verbose

    async def did_begin_executing_test_plan(self) -> None:
        emit("testPlanStarted")

    async def did_finish_executing_test_plan(self) -> None:
        emit("testPlanFinished")

    async def test_suite_did_start(self, suite: str, started_at: str) -> None:
        emit("suiteStarted", name=suite)

    async def test_suite_did_finish(
        self,
        suite: str,
        finished_at: str,
        run_count: int,
        failures: int,
        unexpected: int,
        test_duration: float,
        total_duration: float,
        skipped: int,
        expected_failures: int,
        uncaught_exceptions: int,
    ) -> None:
        emit(
            "suiteFinished",
            name=suite,
            runCount=run_count,
            failures=failures,
            skipped=skipped,
            duration=total_duration,
        )

    async def test_case_did_start(self, test_class: str, method: str) -> None:
        emit("testStarted", suite=test_class, name=method)

    async def test_case_did_finish(self, result: XCTestCaseResult) -> None:
        status = result.status.lower()
        if status not in ("passed", "failed", "skipped"):
            status = "failed" if "fail" in status else "passed"
        emit(
            "testFinished",
            suite=result.test_class,
            name=result.method,
            status=status,
            duration=result.duration,
        )

    async def test_case_did_fail(self, test_class: str, method: str, message: str, file: str, line: int) -> None:
        emit(
            "testFailure",
            suite=test_class,
            name=method,
            message=message,
            file=file or None,
            line=line if line and line > 0 else None,
        )

    async def log_message(self, message: str) -> None:
        if self.verbose and message.strip():
            emit("log", message=message.rstrip())

    async def log_debug_message(self, message: str) -> None:
        if self.verbose and message.strip():
            emit("log", message=message.rstrip())

    async def did_fail_to_bootstrap(self, error: NSError) -> None:
        emit("error", message=f"Test runner failed to bootstrap: {error}")

    async def initialization_for_ui_testing_did_fail(self, error: NSError) -> None:
        emit("error", message=f"Test initialization failed: {error}")


@dataclass
class RunnerConfig:
    udid: str
    connection_type: str
    app_bundle_id: str
    test_bundle_name: str
    test_target_name: str
    filters: list[str]
    timeout_seconds: float
    verbose: bool


def build_filter_identifiers(filters: list[str]) -> tuple[Optional[set[str]], Optional[XCTTestIdentifierSet]]:
    clean_filters = [f.strip() for f in filters if f and f.strip()]
    if not clean_filters:
        return None, None

    identifiers: list[XCTTestIdentifier] = []
    strings: set[str] = set()
    for spec in clean_filters:
        parts = [p for p in spec.split("/") if p]
        if not parts:
            raise ValueError(f"Invalid test filter '{spec}'")
        if len(parts) == 1:
            # Swift Testing @Suite uses options=1 (IsContainer); XCTestCase uses options=3 (IsContainer | ClassAndMethodSemantics).
            identifiers.append(XCTTestIdentifier(components=parts, options=1))
            identifiers.append(XCTTestIdentifier(components=parts, options=3))
            strings.add(parts[0])
        else:
            # Swift Testing @Test uses options=0; XCTestCase method uses options=2.
            identifiers.append(XCTTestIdentifier(components=parts, options=0))
            identifiers.append(XCTTestIdentifier(components=parts, options=2))
            strings.add("/".join(parts))
            last = parts[-1]
            if not last.endswith(")") and "(" not in last:
                with_parens = parts[:-1] + [f"{last}()"]
                identifiers.append(XCTTestIdentifier(components=with_parens, options=0))
                strings.add("/".join(with_parens))

    if not identifiers:
        raise ValueError(f"Invalid test filter(s): {', '.join(clean_filters)}")
    return strings, XCTTestIdentifierSet(identifiers=identifiers)


def build_hosted_test_configuration(
    session_id: NSUUID,
    product_major_version: int,
    app_info: dict[str, Any],
    config: RunnerConfig,
) -> XCTestConfiguration:
    app_path = app_info["Path"]
    test_bundle_url = NSURL(None, f"file://{app_path}/PlugIns/{config.test_bundle_name}")
    automation_path = (
        "/System/Developer/Library/PrivateFrameworks/XCTAutomationSupport.framework"
        if product_major_version >= 17
        else "/Developer/Library/PrivateFrameworks/XCTAutomationSupport.framework"
    )

    tests_to_run, test_ids_to_run = build_filter_identifiers(config.filters)

    return XCTestConfiguration({
        "testBundleURL": test_bundle_url,
        "sessionIdentifier": session_id,
        "productModuleName": config.test_target_name,
        "initializeForUITesting": False,
        "automationFrameworkPath": automation_path,
        "targetApplicationArguments": [],
        "targetApplicationBundleID": None,
        "targetApplicationEnvironment": None,
        "targetApplicationPath": None,
        "testsToRun": tests_to_run,
        "testIdentifiersToRun": test_ids_to_run,
        "testsToSkip": None,
        "testIdentifiersToSkip": None,
        "testsMustRunOnMainThread": True,
        "reportResultsToIDE": True,
        "reportActivities": False,
        "testApplicationDependencies": None,
    })


def build_hosted_launch_args(
    product_major_version: int,
    session_id: NSUUID,
    app_info: dict[str, Any],
    config: RunnerConfig,
    xctest_rel_path: str,
) -> tuple[list[str], dict[str, str], dict[str, Any]]:
    app_container = app_info.get("Container", "")
    app_path = app_info["Path"]
    exec_name = app_info["CFBundleExecutable"]

    app_env: dict[str, str] = {
        "CA_ASSERT_MAIN_THREAD_TRANSACTIONS": "0",
        "CA_DEBUG_TRANSACTIONS": "0",
        "DYLD_FRAMEWORK_PATH": f"{app_path}/Frameworks:",
        "DYLD_LIBRARY_PATH": f"{app_path}/Frameworks",
        "MTC_CRASH_ON_REPORT": "1",
        "NSUnbufferedIO": "YES",
        "OS_ACTIVITY_DT_MODE": "YES",
        "SQLITE_ENABLE_THREAD_ASSERTIONS": "1",
        "XCTestBundlePath": f"{app_path}/PlugIns/{config.test_bundle_name}",
        "XCInjectBundleInto": f"{app_path}/{exec_name}",
        "XCODE_DBG_XPC_EXCLUSIONS": "com.apple.dt.xctestSymbolicator",
        "XCTestSessionIdentifier": str(session_id).upper(),
    }

    if product_major_version >= 17:
        app_env["DYLD_INSERT_LIBRARIES"] = "/System/Developer/usr/lib/libXCTestBundleInject.dylib"
        app_env["DYLD_FRAMEWORK_PATH"] = f"{app_path}/Frameworks:/System/Developer/Library/Frameworks:"
        app_env["DYLD_LIBRARY_PATH"] = f"{app_path}/Frameworks:/System/Developer/usr/lib"
        app_env["XCTestConfigurationFilePath"] = ""
        app_env["XCTestManagerVariant"] = "DDI"
    else:
        app_env["DYLD_INSERT_LIBRARIES"] = "/Developer/usr/lib/libXCTestBundleInject.dylib"
        app_env["DYLD_FRAMEWORK_PATH"] = f"{app_path}/Frameworks:/Developer/Library/Frameworks:"
        app_env["DYLD_LIBRARY_PATH"] = f"{app_path}/Frameworks:/Developer/usr/lib"
        app_env["XCTestConfigurationFilePath"] = f"{app_container}/{xctest_rel_path}"

    app_args = [
        "-NSTreatUnknownArgumentsAsOpen",
        "NO",
        "-ApplePersistenceIgnoreState",
        "YES",
    ]

    app_options: dict[str, Any] = {"StartSuspendedKey": False, "KillExisting": True}
    if product_major_version >= 12:
        app_options["ActivateSuspended"] = True

    return app_args, app_env, app_options


async def run_hosted_tests(provider: LockdownServiceProvider, config: RunnerConfig) -> int:
    async with InstallationProxyService(lockdown=provider) as install_service:
        apps = await install_service.get_apps(bundle_identifiers=[config.app_bundle_id])
        if config.app_bundle_id not in apps:
            emit("error", message=f"App '{config.app_bundle_id}' is not installed on device {config.udid}")
            return 1
        app_info = apps[config.app_bundle_id]

    product_major = Version(provider.product_version).major
    sid = NSUUID.uuid4()
    xctest_rel_path = f"tmp/{str(sid).upper()}.xctestconfiguration"
    xctest_config = build_hosted_test_configuration(sid, product_major, app_info, config)

    if product_major < 17:
        archived = archiver.archive(xctest_config)
        async with await HouseArrestService.create(provider, config.app_bundle_id) as ha:
            await ha.set_file_contents(xctest_rel_path, archived)

    test_done = asyncio.Event()
    listener = StreamingTestListener(verbose=config.verbose)

    dvt_provider = InstrumentsDvtProvider(provider)
    ctrl_tm = _TestManagerProvider(provider)
    main_tm = _TestManagerProvider(provider)

    async with dvt_provider, ctrl_tm, main_tm:
        for tm in (ctrl_tm, main_tm):
            tm.dtx.ctx["xctest_config"] = xctest_config
            tm.dtx.ctx["test_done_event"] = test_done
            tm.dtx.ctx["xcuitest_listener"] = listener

        ctrl_proxy = ProxyIdeToDaemonService(ctrl_tm)
        main_proxy = ProxyIdeToDaemonService(main_tm)
        proc_ctrl = ProcessControlChannel(dvt_provider)
        driver_ch = ProxyIdeToDriverService(main_tm)

        async with ctrl_proxy, main_proxy, proc_ctrl:
            ctrl_daemon = cast(XCTestManager_DaemonConnectionInterface, ctrl_proxy.service.remote_service)
            main_daemon = cast(XCTestManager_DaemonConnectionInterface, main_proxy.service.remote_service)
            deadline = (
                asyncio.get_running_loop().time() + config.timeout_seconds
                if config.timeout_seconds > 0
                else None
            )

            def remaining_timeout() -> Optional[float]:
                if deadline is None:
                    return None
                remaining = deadline - asyncio.get_running_loop().time()
                if remaining <= 0:
                    raise asyncio.TimeoutError()
                return remaining

            try:
                await asyncio.wait_for(ctrl_daemon.init_ctrl_session(product_major), timeout=remaining_timeout())
                await asyncio.wait_for(
                    main_daemon.init_session(product_major, sid, xctest_config),
                    timeout=remaining_timeout(),
                )

                launch_args, launch_env, launch_options = build_hosted_launch_args(
                    product_major, sid, app_info, config, xctest_rel_path
                )
                pid = await asyncio.wait_for(
                    proc_ctrl.service.launch_suspended_process(
                        "", config.app_bundle_id, launch_env, launch_args, launch_options
                    ),
                    timeout=remaining_timeout(),
                )

                if product_major < 17:
                    await asyncio.wait_for(asyncio.sleep(1.0), timeout=remaining_timeout())

                authorized = await asyncio.wait_for(
                    ctrl_daemon.authorize_test(product_major, pid),
                    timeout=remaining_timeout(),
                )
                if not authorized:
                    emit("error", message=f"testmanagerd failed to authorize test process pid={pid}")
                    return 1

                async with driver_ch:
                    driver_iface = driver_ch.remote_service
                    await asyncio.wait_for(
                        driver_iface.start_executing_test_plan(XCODE_VERSION),
                        timeout=remaining_timeout(),
                    )

                    done_fut = asyncio.create_task(test_done.wait(), name="test-done")
                    disc_fut = asyncio.create_task(main_tm.dtx.wait_disconnected(), name="test-disc")
                    try:
                        done_set, _ = await asyncio.wait(
                            {done_fut, disc_fut},
                            timeout=remaining_timeout(),
                            return_when=asyncio.FIRST_COMPLETED,
                        )
                    finally:
                        done_fut.cancel()
                        disc_fut.cancel()
                        with suppress(asyncio.CancelledError, Exception):
                            await asyncio.gather(done_fut, disc_fut, return_exceptions=True)

                    if not done_set:
                        emit("error", message=f"Timed out waiting for tests after {config.timeout_seconds:.0f}s")
                        return 1
                    if not test_done.is_set():
                        emit("error", message="Device test session disconnected before finishing test plan")
                        return 1
            except asyncio.TimeoutError:
                emit("error", message=f"Timed out waiting for tests after {config.timeout_seconds:.0f}s")
                return 1

    return 0


async def async_main(config: RunnerConfig) -> int:
    conn_type = "USB" if config.connection_type == "usb" else "Network"
    lockdown = await create_using_usbmux(serial=config.udid, connection_type=conn_type)
    ios_version = lockdown.product_version
    device_name = lockdown.all_values.get("DeviceName", config.udid)
    emit("sessionStarted", iosVersion=ios_version, deviceName=device_name)

    if Version(ios_version).major >= 17:
        await lockdown.close()
        is_network = config.connection_type == "network"
        async with UserspaceRsdTunnel(
            serial=config.udid,
            autopair=True,
            remotepairing=is_network,
        ) as rsd:
            services = rsd.peer_info.get("Services", {})
            if "com.apple.dt.testmanagerd.remote" not in services:
                emit("log", message="Mounting Personalized DeveloperDiskImage...")
                await auto_mount(rsd)
            return await run_hosted_tests(rsd, config)
    else:
        try:
            await auto_mount(lockdown)
            return await run_hosted_tests(lockdown, config)
        finally:
            await lockdown.close()


def _prefer_ipv4_for_external_hosts() -> None:
    orig_getaddrinfo = socket.getaddrinfo

    def _getaddrinfo(host: Any, port: Any, family: int = 0, *args: Any, **kwargs: Any) -> Any:
        if family == 0 and isinstance(host, str) and not host.startswith("fe80:") and ":" not in host:
            return orig_getaddrinfo(host, port, socket.AF_INET, *args, **kwargs)
        return orig_getaddrinfo(host, port, family, *args, **kwargs)

    socket.getaddrinfo = _getaddrinfo  # type: ignore[assignment]


def main() -> int:
    raw = sys.stdin.read()
    if not raw.strip():
        emit("error", message="Empty runner configuration")
        return 1
    payload = json.loads(raw)
    config = RunnerConfig(
        udid=payload["udid"],
        connection_type=payload.get("connectionType", "usb"),
        app_bundle_id=payload["appBundleID"],
        test_bundle_name=payload["testBundleName"],
        test_target_name=payload["testTargetName"],
        filters=payload.get("filters", []),
        timeout_seconds=float(payload.get("timeoutSeconds", 300.0)),
        verbose=bool(payload.get("verbose", False)),
    )

    logging.basicConfig(
        level=logging.DEBUG if config.verbose else logging.WARNING,
        format="%(levelname)s %(name)s: %(message)s",
        stream=sys.stderr,
    )
    _prefer_ipv4_for_external_hosts()

    loop = asyncio.new_event_loop()
    asyncio.set_event_loop(loop)
    main_task = loop.create_task(async_main(config))

    def _cancel_on_signal() -> None:
        if not main_task.done():
            main_task.cancel()

    for sig in (signal.SIGINT, signal.SIGTERM):
        with suppress(NotImplementedError):
            loop.add_signal_handler(sig, _cancel_on_signal)

    try:
        return loop.run_until_complete(main_task)
    except asyncio.CancelledError:
        emit("error", message="Test run cancelled")
        return 130
    except ConnectionTerminatedError as exc:
        emit("error", message=f"Device connection terminated: {exc}")
        return 1
    except Exception as exc:
        emit("error", message=f"{type(exc).__name__}: {exc}")
        return 1
    finally:
        loop.close()


if __name__ == "__main__":
    sys.exit(main())

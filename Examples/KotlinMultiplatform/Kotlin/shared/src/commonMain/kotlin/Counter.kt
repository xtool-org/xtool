package demo

expect fun platformLabel(): String

class Counter {
    private var value = 0
    fun increment(): String = "${platformLabel()} · ${++value}"
}

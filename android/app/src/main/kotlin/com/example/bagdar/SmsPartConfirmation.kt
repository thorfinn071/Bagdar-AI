package com.example.bagdar

internal enum class SmsSendStatus(val channelValue: String) {
    ACCEPTED("accepted"),
    REJECTED("rejected"),
    UNCONFIRMED("unconfirmed"),
}

/** Aggregates send acknowledgements by segment index. */
internal class SmsPartConfirmation(partCount: Int) {
    private val parts = arrayOfNulls<Boolean>(partCount)
    private var remaining = partCount
    private var accepted = 0
    var status: SmsSendStatus? = null
        private set

    fun record(index: Int, sent: Boolean): SmsSendStatus? {
        if (status != null || index !in parts.indices || parts[index] != null) return null
        parts[index] = sent
        if (sent) accepted++
        remaining--
        if (remaining != 0) return null
        return finish(when (accepted) {
            parts.size -> SmsSendStatus.ACCEPTED
            0 -> SmsSendStatus.REJECTED
            else -> SmsSendStatus.UNCONFIRMED
        })
    }

    fun finish(outcome: SmsSendStatus): SmsSendStatus? {
        if (status != null) return null
        status = outcome
        return outcome
    }
}

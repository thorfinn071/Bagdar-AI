package com.example.bagdar

internal enum class SmsSendStatus(val channelValue: String) {
    ACCEPTED("accepted"),
    RETRYABLE("retryable"),
    REJECTED("rejected"),
    UNCONFIRMED("unconfirmed"),
}

/** Aggregates send acknowledgements by segment index. */
internal class SmsPartConfirmation(partCount: Int) {
    private val parts = arrayOfNulls<SmsSendStatus>(partCount)
    private var remaining = partCount
    private var accepted = 0
    private var retryable = 0
    var status: SmsSendStatus? = null
        private set

    fun record(index: Int, outcome: SmsSendStatus): SmsSendStatus? {
        if (status != null || index !in parts.indices || parts[index] != null) return null
        parts[index] = outcome
        if (outcome == SmsSendStatus.ACCEPTED) accepted++
        if (outcome == SmsSendStatus.RETRYABLE) retryable++
        remaining--
        if (remaining != 0) return null
        return finish(when (accepted) {
            parts.size -> SmsSendStatus.ACCEPTED
            0 -> when {
                parts.contains(SmsSendStatus.UNCONFIRMED) -> SmsSendStatus.UNCONFIRMED
                retryable == parts.size -> SmsSendStatus.RETRYABLE
                else -> SmsSendStatus.REJECTED
            }
            else -> SmsSendStatus.UNCONFIRMED
        })
    }

    fun finish(outcome: SmsSendStatus): SmsSendStatus? {
        if (status != null) return null
        status = outcome
        return outcome
    }
}

"""Error envelope.

Every error carries an English and a Hindi message. The Hindi string is required, not
optional: a Hindi-first app whose errors are English is not Hindi-first, and the people
using this product may read little English.
"""

from __future__ import annotations

from typing import Any

from fastapi import HTTPException

__all__ = ["AppError", "ErrorCode", "as_http_exception"]


class ErrorCode:
    OTP_RATE_LIMITED = "OTP_RATE_LIMITED"
    OTP_INVALID = "OTP_INVALID"
    OTP_EXPIRED = "OTP_EXPIRED"
    OTP_ATTEMPTS_EXCEEDED = "OTP_ATTEMPTS_EXCEEDED"
    AUTH_REQUIRED = "AUTH_REQUIRED"
    GOOGLE_AUTH_NOT_CONFIGURED = "GOOGLE_AUTH_NOT_CONFIGURED"
    GOOGLE_TOKEN_INVALID = "GOOGLE_TOKEN_INVALID"
    GOOGLE_ACCOUNT_NOT_LINKED = "GOOGLE_ACCOUNT_NOT_LINKED"
    GOOGLE_ACCOUNT_ALREADY_LINKED = "GOOGLE_ACCOUNT_ALREADY_LINKED"
    AUTH_INVALID = "AUTH_INVALID"
    DEVICE_ASSERTION_INVALID = "DEVICE_ASSERTION_INVALID"
    DEVICE_REVOKED = "DEVICE_REVOKED"
    DEVICE_UNKNOWN = "DEVICE_UNKNOWN"
    REAUTH_REQUIRED = "REAUTH_REQUIRED"
    PIN_INVALID = "PIN_INVALID"
    PIN_LOCKED = "PIN_LOCKED"
    FORBIDDEN = "FORBIDDEN"
    NOT_FOUND = "NOT_FOUND"
    VALIDATION_FAILED = "VALIDATION_FAILED"
    IDEMPOTENCY_CONFLICT = "IDEMPOTENCY_CONFLICT"
    # Saved from details that someone else has since changed (F6 business details).
    STALE_VERSION = "STALE_VERSION"
    # The entry was already taken back (F7.6): one reversal per entry.
    ALREADY_REVERSED = "ALREADY_REVERSED"
    # A fingerprint check the server could not accept (D-065): use the PIN instead.
    BIOMETRIC_INVALID = "BIOMETRIC_INVALID"
    SMS_NOT_CONFIGURED = "SMS_NOT_CONFIGURED"
    # Voice V1 (D-057).
    VOICE_NOT_CONFIGURED = "VOICE_NOT_CONFIGURED"
    VOICE_TICKET_INVALID = "VOICE_TICKET_INVALID"
    VOICE_RATE_LIMITED = "VOICE_RATE_LIMITED"
    VOICE_DAILY_LIMIT = "VOICE_DAILY_LIMIT"
    VOICE_STT_UNAVAILABLE = "VOICE_STT_UNAVAILABLE"
    VOICE_STT_TIMEOUT = "VOICE_STT_TIMEOUT"
    VOICE_PROTOCOL = "VOICE_PROTOCOL"
    VOICE_STREAM_OPEN = "VOICE_STREAM_OPEN"


_MESSAGES: dict[str, tuple[str, str]] = {
    ErrorCode.OTP_RATE_LIMITED: (
        "Too many code requests. Please wait and try again.",
        "बहुत बार कोड मांगा गया है। कुछ देर बाद कोशिश करें।",
    ),
    ErrorCode.OTP_INVALID: ("That code is not correct.", "यह कोड सही नहीं है।"),
    ErrorCode.OTP_EXPIRED: (
        "That code has expired. Please request a new one.",
        "कोड की समय सीमा खत्म हो गई। नया कोड मांगें।",
    ),
    ErrorCode.OTP_ATTEMPTS_EXCEEDED: (
        "Too many wrong attempts. Please request a new code.",
        "बहुत बार गलत कोड डाला गया। नया कोड मांगें।",
    ),
    ErrorCode.AUTH_REQUIRED: ("Please sign in.", "कृपया साइन इन करें।"),
    ErrorCode.GOOGLE_AUTH_NOT_CONFIGURED: (
        "Google sign-in is not configured on this server.",
        "इस सर्वर पर Google साइन-इन सेट नहीं है।",
    ),
    ErrorCode.GOOGLE_TOKEN_INVALID: (
        "Google sign-in could not be verified. Please try again.",
        "Google साइन-इन की पुष्टि नहीं हो सकी। फिर कोशिश करें।",
    ),
    ErrorCode.GOOGLE_ACCOUNT_NOT_LINKED: (
        "This Google account is not linked to a shop yet.",
        "यह Google खाता अभी किसी दुकान से नहीं जुड़ा है।",
    ),
    ErrorCode.GOOGLE_ACCOUNT_ALREADY_LINKED: (
        "This Google account is already linked to another user.",
        "यह Google खाता पहले से किसी दूसरे उपयोगकर्ता से जुड़ा है।",
    ),
    ErrorCode.AUTH_INVALID: (
        "Your session has ended. Please sign in again.",
        "आपका सेशन खत्म हो गया। दोबारा साइन इन करें।",
    ),
    ErrorCode.DEVICE_ASSERTION_INVALID: (
        "This device could not be verified.",
        "यह डिवाइस सत्यापित नहीं हो सका।",
    ),
    ErrorCode.DEVICE_REVOKED: (
        "This device's access has been removed by the owner.",
        "मालिक ने इस डिवाइस की अनुमति हटा दी है।",
    ),
    ErrorCode.DEVICE_UNKNOWN: ("This device is not registered.", "यह डिवाइस रजिस्टर नहीं है।"),
    ErrorCode.REAUTH_REQUIRED: (
        "Please enter your PIN to continue.",
        "आगे बढ़ने के लिए अपना PIN डालें।",
    ),
    ErrorCode.PIN_INVALID: ("That PIN is not correct.", "यह PIN सही नहीं है।"),
    ErrorCode.PIN_LOCKED: (
        "Too many wrong PIN attempts. Please wait and try again.",
        "बहुत बार गलत PIN डाला गया। कुछ देर बाद कोशिश करें।",
    ),
    ErrorCode.FORBIDDEN: (
        "You do not have permission for this.",
        "आपको इसकी अनुमति नहीं है।",
    ),
    ErrorCode.NOT_FOUND: ("Not found.", "नहीं मिला।"),
    ErrorCode.VALIDATION_FAILED: ("Some details are not valid.", "कुछ जानकारी सही नहीं है।"),
    ErrorCode.IDEMPOTENCY_CONFLICT: (
        "This entry was already saved with different details.",
        "यह एंट्री पहले अलग जानकारी के साथ सेव हो चुकी है।",
    ),
    ErrorCode.STALE_VERSION: (
        "These details were changed from another phone. Check the latest and save again.",
        "यह जानकारी दूसरे फ़ोन से बदली गई है। नई जानकारी देखकर फिर से सेव करें।",
    ),
    ErrorCode.ALREADY_REVERSED: (
        "This entry has already been removed.",
        "यह एंट्री पहले ही हटाई जा चुकी है।",
    ),
    ErrorCode.BIOMETRIC_INVALID: (
        "The fingerprint check could not be accepted. Please use your PIN.",
        "फिंगरप्रिंट की जाँच नहीं हो सकी। कृपया PIN डालें।",
    ),
    ErrorCode.SMS_NOT_CONFIGURED: (
        "SMS delivery is not configured on this server.",
        "इस सर्वर पर SMS भेजना सेट नहीं है।",
    ),
    ErrorCode.VOICE_NOT_CONFIGURED: (
        "Voice is not set up on this server yet. Please type instead.",
        "इस सर्वर पर आवाज़ अभी सेट नहीं है। कृपया टाइप करें।",
    ),
    ErrorCode.VOICE_TICKET_INVALID: (
        "The voice session could not be started. Please try again.",
        "आवाज़ सेशन शुरू नहीं हो सका। दोबारा कोशिश करें।",
    ),
    ErrorCode.VOICE_RATE_LIMITED: (
        "Too many voice requests just now. Please wait a moment.",
        "अभी बहुत बार आवाज़ इस्तेमाल हुई है। थोड़ी देर रुकें।",
    ),
    ErrorCode.VOICE_DAILY_LIMIT: (
        "Today's voice limit for this shop is used up. Please type instead.",
        "इस दुकान की आज की आवाज़ सीमा पूरी हो गई। कृपया टाइप करें।",
    ),
    ErrorCode.VOICE_STT_UNAVAILABLE: (
        "Speech recognition is not available right now. Please type instead.",
        "आवाज़ पहचान अभी उपलब्ध नहीं है। कृपया टाइप करें।",
    ),
    ErrorCode.VOICE_STT_TIMEOUT: (
        "Speech recognition took too long. Please try again.",
        "आवाज़ पहचानने में बहुत समय लगा। दोबारा कोशिश करें।",
    ),
    ErrorCode.VOICE_STREAM_OPEN: (
        "This phone is already recording. Finish that first.",
        "यह फ़ोन पहले से रिकॉर्ड कर रहा है। पहले उसे पूरा करें।",
    ),
    ErrorCode.VOICE_PROTOCOL: (
        "The app sent something the server did not understand.",
        "ऐप ने कुछ ऐसा भेजा जो सर्वर नहीं समझ सका।",
    ),
}

_STATUS: dict[str, int] = {
    ErrorCode.OTP_RATE_LIMITED: 429,
    ErrorCode.OTP_INVALID: 400,
    ErrorCode.OTP_EXPIRED: 400,
    ErrorCode.OTP_ATTEMPTS_EXCEEDED: 429,
    ErrorCode.AUTH_REQUIRED: 401,
    ErrorCode.GOOGLE_AUTH_NOT_CONFIGURED: 503,
    ErrorCode.GOOGLE_TOKEN_INVALID: 401,
    ErrorCode.GOOGLE_ACCOUNT_NOT_LINKED: 404,
    ErrorCode.GOOGLE_ACCOUNT_ALREADY_LINKED: 409,
    ErrorCode.AUTH_INVALID: 401,
    ErrorCode.DEVICE_ASSERTION_INVALID: 401,
    ErrorCode.DEVICE_REVOKED: 403,
    ErrorCode.DEVICE_UNKNOWN: 401,
    ErrorCode.REAUTH_REQUIRED: 403,
    ErrorCode.PIN_INVALID: 400,
    # Same precedent as OTP_ATTEMPTS_EXCEEDED: too many attempts, wait before
    # retrying.
    ErrorCode.PIN_LOCKED: 429,
    ErrorCode.FORBIDDEN: 403,
    ErrorCode.NOT_FOUND: 404,
    ErrorCode.VALIDATION_FAILED: 422,
    ErrorCode.IDEMPOTENCY_CONFLICT: 409,
    ErrorCode.STALE_VERSION: 409,
    ErrorCode.ALREADY_REVERSED: 409,
    # 400 like PIN_INVALID: a 401 would send the app into a session renewal.
    ErrorCode.BIOMETRIC_INVALID: 400,
    ErrorCode.SMS_NOT_CONFIGURED: 503,
    ErrorCode.VOICE_NOT_CONFIGURED: 503,
    ErrorCode.VOICE_TICKET_INVALID: 401,
    ErrorCode.VOICE_RATE_LIMITED: 429,
    ErrorCode.VOICE_DAILY_LIMIT: 429,
    ErrorCode.VOICE_STT_UNAVAILABLE: 502,
    ErrorCode.VOICE_STT_TIMEOUT: 504,
    ErrorCode.VOICE_PROTOCOL: 400,
    ErrorCode.VOICE_STREAM_OPEN: 409,
}


class AppError(Exception):
    def __init__(self, code: str, *, details: dict[str, Any] | None = None) -> None:
        self.code = code
        self.details = details or {}
        message_en, message_hi = _MESSAGES.get(
            code, ("Something went wrong.", "कुछ गड़बड़ हो गई।")
        )
        self.message_en = message_en
        self.message_hi = message_hi
        self.status_code = _STATUS.get(code, 400)
        super().__init__(f"{code}: {message_en}")

    def to_dict(self) -> dict[str, Any]:
        return {
            "error": {
                "code": self.code,
                "message_en": self.message_en,
                "message_hi": self.message_hi,
                "details": self.details,
            }
        }


def as_http_exception(error: AppError) -> HTTPException:
    return HTTPException(status_code=error.status_code, detail=error.to_dict())

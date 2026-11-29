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
    SMS_NOT_CONFIGURED = "SMS_NOT_CONFIGURED"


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
    ErrorCode.SMS_NOT_CONFIGURED: (
        "SMS delivery is not configured on this server.",
        "इस सर्वर पर SMS भेजना सेट नहीं है।",
    ),
}

_STATUS: dict[str, int] = {
    ErrorCode.OTP_RATE_LIMITED: 429,
    ErrorCode.OTP_INVALID: 400,
    ErrorCode.OTP_EXPIRED: 400,
    ErrorCode.OTP_ATTEMPTS_EXCEEDED: 429,
    ErrorCode.AUTH_REQUIRED: 401,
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
    ErrorCode.SMS_NOT_CONFIGURED: 503,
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

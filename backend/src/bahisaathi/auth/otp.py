"""OtpSenderPort and its implementations.

Project constraint: "If credentials, recordings or accounts are missing, say so and
stop that part. Never simulate success."

So there is no fake SMS sender. `ConsoleOtpSender` is a *development* sender: it writes
the code to the server log, returns a reference that says plainly that nothing was
sent, and `Settings.assert_production_safe()` refuses to start with it in production.
It never claims delivery.

A real provider also needs DLT registration in India (entity id, registered header and
approved template) before a transactional SMS will be delivered at all. That is a
paid-service decision for the project owner, so `UnconfiguredOtpSender` is what runs
when `BAHI_OTP_SENDER` names a provider with no credentials: it raises
SMS_NOT_CONFIGURED, which surfaces as a 503 rather than a sign-in that silently
succeeds with no message.
"""

from __future__ import annotations

import logging
from dataclasses import dataclass
from typing import Protocol

from bahisaathi.core.errors import AppError, ErrorCode

__all__ = [
    "ConsoleOtpSender",
    "OtpSenderPort",
    "RecordingOtpSender",
    "SendResult",
    "UnconfiguredOtpSender",
    "build_otp_sender",
]

logger = logging.getLogger("bahisaathi.otp")


@dataclass(frozen=True, slots=True)
class SendResult:
    sender: str
    # Provider message id, or an explicit marker that nothing left the server.
    delivery_ref: str
    # False means no SMS was delivered to a real phone. Callers must not describe an
    # unsent code as sent.
    delivered_to_phone: bool


class OtpSenderPort(Protocol):
    name: str

    def send(self, phone: str, code: str, *, purpose: str) -> SendResult: ...


class ConsoleOtpSender:
    """Development only. Logs the code; sends nothing."""

    name = "console"

    def send(self, phone: str, code: str, *, purpose: str) -> SendResult:
        tail = phone[-4:]
        logger.warning(
            "DEV OTP (no SMS sent) purpose=%s phone=***%s code=%s", purpose, tail, code
        )
        return SendResult(
            sender=self.name,
            delivery_ref="NOT_SENT:console-dev-sender",
            delivered_to_phone=False,
        )


class UnconfiguredOtpSender:
    """A named provider with no credentials. Fails loudly instead of pretending."""

    def __init__(self, provider: str) -> None:
        self.name = provider

    def send(self, phone: str, code: str, *, purpose: str) -> SendResult:
        raise AppError(
            ErrorCode.SMS_NOT_CONFIGURED,
            details={
                "provider": self.name,
                "needs": [
                    "provider API credentials",
                    "DLT entity id and registered header",
                    "approved DLT template for the sign-in message",
                ],
            },
        )


class RecordingOtpSender:
    """Test double. Lives here only so tests can assert on what was 'sent'.

    Test doubles are permitted inside automated tests only (CLAUDE.md rule 10), and
    `build_otp_sender` will not construct this one outside the test environment.
    """

    name = "recording"

    def __init__(self) -> None:
        self.sent: list[tuple[str, str, str]] = []

    def send(self, phone: str, code: str, *, purpose: str) -> SendResult:
        self.sent.append((phone, code, purpose))
        return SendResult(
            sender=self.name, delivery_ref=f"test-{len(self.sent)}", delivered_to_phone=True
        )

    def last_code(self) -> str:
        if not self.sent:
            raise AssertionError("no OTP was sent")
        return self.sent[-1][1]


def build_otp_sender(name: str, *, environment: str) -> OtpSenderPort:
    if name == "console":
        if environment == "production":
            raise RuntimeError(
                "BAHI_OTP_SENDER=console delivers no SMS and is refused in production"
            )
        return ConsoleOtpSender()
    if name == "recording":
        if environment != "test":
            raise RuntimeError("the recording OTP sender is for tests only")
        return RecordingOtpSender()
    # Any other name is a real provider we have no credentials for yet.
    return UnconfiguredOtpSender(name)

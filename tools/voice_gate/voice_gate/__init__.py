"""Charan B, B1: does an on-device wake word + voice match meet the owner's targets?

Laptop-only measurement harness. It reads the owner's own recordings, keeps every
intermediate in memory and writes numbers only -- never audio (rule 12).
"""

SAMPLE_RATE = 16_000

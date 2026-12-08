"""A deterministic network-free first workspace task; no agent credentials."""
import json
from pathlib import Path


def primes_below(limit):
    sieve = bytearray(b"\x01") * limit
    sieve[:2] = b"\x00\x00"
    for divisor in range(2, int(limit ** 0.5) + 1):
        if sieve[divisor]:
            sieve[divisor * divisor:limit:divisor] = b"\x00" * len(range(divisor * divisor, limit, divisor))
    return [number for number, is_prime in enumerate(sieve) if is_prime]


primes = primes_below(10000)
assert len(primes) == 1229
assert sum(primes) == 5736396
payload = {"schemaVersion": 1, "limit": 10000, "primeCount": len(primes), "sum": sum(primes), "algorithm": "sieve of Eratosthenes"}
Path("workstation-result.json").write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
print("Computed and verified 1,229 primes; artifact ready.")

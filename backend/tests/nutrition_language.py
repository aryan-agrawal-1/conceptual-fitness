from __future__ import annotations

import re


JUDGEMENT = re.compile(
    r"\b(ate|overeat\w*|over-?ate|too much|too many|over ?do\w*|bad|good|fail\w*|cheat\w*|guilt\w*|sinful|naughty|"
    r"junk|unhealthy|clean|burn (it|this|that) off|make up for|earn\w*|excess\w*|blew|slip\w*|on track|off track)\b",
    re.IGNORECASE)


def assert_safe_nutrition_text(*texts):
    for text in texts:
        found = JUDGEMENT.search(text or "")
        assert not found, f"{found.group()!r} is not allowed in {text!r}"

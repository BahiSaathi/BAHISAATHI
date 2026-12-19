"""Basic mode: understand simple Hinglish commands without any AI key.

Used only when `BAHI_GEMINI_API_KEY` is not set, so the voice and chat demo still works
from a plain `docker compose up`. It returns the same typed command shape as the Gemini
path (intent + names + numbers *as text*); everything after that -- matching names to
the shop's own customers and items, parsing paise, computing totals, read-back and the
shopkeeper's "Haan" -- is the same validated code (rule 1, rule 5).

Deliberately simple: keywords and patterns, no guessing. Spoken numbers ("paanch sau",
"do hazaar", "dedh kilo") become digits first; a number is a *price* only when it is
said with rupees/rs/₹, so "1 packet Maggi" is never read as ₹1.
"""

from __future__ import annotations

import re
from typing import Any

_UNIT_WORDS = {
    "kg": "kg", "kilo": "kg", "kilos": "kg", "kgs": "kg", "kilogram": "kg", "kilograms": "kg",
    "g": "g", "gm": "g", "gms": "g", "gram": "g", "grams": "g",
    "l": "l", "litre": "l", "liter": "l", "litres": "l", "liters": "l", "ltr": "l",
    "ml": "ml",
    "packet": "packet", "packets": "packet", "pack": "packet", "packs": "packet",
    "pkt": "packet", "pouch": "packet",
    "pcs": "pcs", "pc": "pcs", "piece": "pcs", "pieces": "pcs", "nag": "pcs",
    "dozen": "dozen", "darjan": "dozen", "darjen": "dozen",
    "box": "box", "boxes": "box", "dabba": "box", "dibba": "box",
}
_UNITS_RE = "|".join(sorted(_UNIT_WORDS, key=len, reverse=True))
_CURRENCY = r"(?:rupaye|rupaiye|rupees|rupee|rupay|rs|inr)"
_SCREENS = {
    "item": "ITEMS", "items": "ITEMS", "saman": "ITEMS", "stock": "ITEMS",
    "party": "PARTIES", "parties": "PARTIES", "customers": "PARTIES", "grahak": "PARTIES",
    "bill": "BILLS", "bills": "BILLS",
    "daybook": "DAYBOOK", "hisaab": "DAYBOOK",
    "home": "HOME", "more": "MORE", "setting": "MORE", "settings": "MORE",
}
# Words that are never part of a person's or an item's name.
_FILLER = {
    "ka", "ki", "ke", "ko", "se", "ne", "me", "mein", "main", "aur", "and", "ek", "naya",
    "nayi", "naye", "new", "customer", "customers", "grahak", "party", "item", "items",
    "saman", "product", "bill", "banao", "bana", "banaiye", "do", "de", "dena", "dijiye",
    "rupaye", "rupaiye", "rupees", "rupee", "rupay", "rs", "inr", "udhaar", "udhar", "udaar",
    "the", "please", "bhai", "ji", "liye", "wala", "wali", "add", "karo", "kar", "kariye",
    "karna", "jodo", "jod", "jodiye", "likho", "likh", "mila", "mile", "diye", "kitna",
    "balance", "khata", "hai", "h", "becho", "sale", "of", "to", "for", "is", "stock",
    "price", "daam", "dam", "rate", "per", "cash", "upi", "online", "naam", "name", "number",
    "phone", "mobile", "mera", "meri", "uska", "unka", "wale", "sirf", "bas", "abhi", "hain",
    "a", "an", "with", "at", "in", "on", "nam", "no", "plus",
}
_ADD_VERB = r"\b(naya|nayi|naye|new|add|jodo|jod|jodiye|banao|bana|create|register)\b"

_NUM_WORDS = {
    "ek": 1, "one": 1, "do": 2, "two": 2, "teen": 3, "three": 3, "char": 4, "chaar": 4,
    "four": 4, "paanch": 5, "panch": 5, "five": 5, "chhe": 6, "chhah": 6, "six": 6,
    "saat": 7, "seven": 7, "aath": 8, "eight": 8, "nau": 9, "nine": 9, "das": 10, "ten": 10,
    "gyarah": 11, "barah": 12, "pandrah": 15, "bees": 20, "twenty": 20, "pachees": 25,
    "tees": 30, "thirty": 30, "chalis": 40, "forty": 40, "pachas": 50, "pachaas": 50,
    "fifty": 50, "sattar": 70, "assi": 80, "nabbe": 90,
}  # multipliers (sau, hazaar, ...) live in _MULT only, or "5 sau" would read as 100
_FRACTIONS = {"aadha": "0.5", "adha": "0.5", "half": "0.5", "dedh": "1.5", "dhai": "2.5",
              "dhaai": "2.5", "sava": "1.25", "paune": "0.75"}
_MULT = {"sau": 100, "hundred": 100, "hazaar": 1000, "hazar": 1000, "hajar": 1000,
         "hajaar": 1000, "thousand": 1000, "lakh": 100000, "lac": 100000}
_NUM_FOLLOW = rf"(?:sau|hundred|hazaar|hazar|hajar|hajaar|thousand|lakh|lac|{_UNITS_RE}|" \
              rf"{_CURRENCY})\b"

_YES = re.compile(r"^(haan|haa|ha|han|hanji|haan ji|yes|yeah|ok|okay|theek|thik|sahi|"
                  r"kar do|karo|jodo|jod do|save|bana do|confirm)\b")
_NO = re.compile(r"^(nahi|nahin|nai|na|no|cancel|mat|rehne do|sirf bill)\b")


# ------------------------------------------------------------------ Devanagari
# Browser speech recognition in Hindi returns Devanagari ("सुरेश को पांच सौ उधार").
# Basic mode matches Roman keywords, so it is transliterated first, simply and
# predictably: consonant + matra, an inherent "a" only before another consonant, and
# "aa" written as "a" -- "suresh ko panch sau udhar". Names are matched fuzzily later.

_DEVA_VOWELS = {
    "अ": "a", "आ": "a", "इ": "i", "ई": "i", "उ": "u", "ऊ": "u", "ऋ": "ri", "ए": "e",
    "ऐ": "ai", "ओ": "o", "औ": "au", "ऑ": "o",
}
_DEVA_MATRAS = {
    "ा": "a", "ि": "i", "ी": "i", "ु": "u", "ू": "u", "ृ": "ri", "े": "e", "ै": "ai",
    "ो": "o", "ौ": "au", "ॉ": "o", "ॅ": "e",
}
_DEVA_CONS = {
    "क": "k", "ख": "kh", "ग": "g", "घ": "gh", "ङ": "n", "च": "ch", "छ": "chh", "ज": "j",
    "झ": "jh", "ञ": "n", "ट": "t", "ठ": "th", "ड": "d", "ढ": "dh", "ण": "n", "त": "t",
    "थ": "th", "द": "d", "ध": "dh", "न": "n", "प": "p", "फ": "ph", "ब": "b", "भ": "bh",
    "म": "m", "य": "y", "र": "r", "ल": "l", "व": "v", "श": "sh", "ष": "sh", "स": "s",
    "ह": "h", "ड़": "d", "ढ़": "dh", "क़": "k", "ख़": "kh", "ग़": "g", "ज़": "z", "फ़": "f",
}
_NUKTA_FORMS = {"ड़": "ड़", "ढ़": "ढ़", "क़": "क़", "ख़": "ख़", "ग़": "ग़",
                "ज़": "ज़", "फ़": "फ़"}
_DEVA_DIGITS = str.maketrans("०१२३४५६७८९", "0123456789")


def _deva_to_roman(text: str) -> str:
    if not re.search(r"[ऀ-ॿ]", text):
        return text
    for composed, decomposed in _NUKTA_FORMS.items():
        text = text.replace(composed, decomposed)
    text = text.translate(_DEVA_DIGITS)
    out: list[str] = []
    chars = list(text)
    i = 0
    while i < len(chars):
        c = chars[i]
        pair = c + chars[i + 1] if i + 1 < len(chars) else ""
        if pair in _DEVA_CONS:
            c, step = pair, 2
        else:
            step = 1
        if c in _DEVA_CONS:
            out.append(_DEVA_CONS[c])
            nxt = chars[i + step] if i + step < len(chars) else ""
            after = chars[i + step + 1] if i + step + 1 < len(chars) else ""
            if nxt in _DEVA_MATRAS:
                out.append(_DEVA_MATRAS[nxt])
                step += 1
            elif nxt == "्":
                step += 1  # virama: no vowel
            elif nxt in _DEVA_CONS or nxt + after in _DEVA_CONS:
                out.append("a")  # inherent vowel before another consonant
            i += step
            continue
        if c in _DEVA_VOWELS:
            out.append(_DEVA_VOWELS[c])
        elif c in ("ं", "ँ"):
            out.append("n")
        elif c == chr(0x0903):  # visarga
            out.append("h")
        elif c in _DEVA_MATRAS or c in ("्", "़"):
            pass
        else:
            out.append(c)
        i += 1
    return "".join(out)


# Common spellings the transliteration gives for keywords, mapped to the Roman ones.
_DEVA_ALIASES = {
    "bil": "bill", "bilal": "bill", "bailens": "balance", "bailans": "balance",
    "die": "diye", "diya": "diye", "rupaye": "rupaye", "rupe": "rupaye", "rupay": "rupaye",
    "kilogram": "kilo", "grahak": "customer", "aitam": "item", "saman": "item",
    "baki": "baki", "chhod": "nahi", "han": "haan", "ha": "haan", "jodie": "jodo",
    "jodiye": "jodo", "joda": "jodo", "dikhaie": "dikhao", "dikhaiye": "dikhao",
    "klier": "clear", "kliyar": "clear", "pemeint": "payment", "pement": "payment",
    "yupiai": "upi", "kaish": "cash", "kesh": "cash", "pekat": "packet", "paiket": "packet",
    "litar": "litre", "darjan": "dozen", "darjen": "dozen", "rupye": "rupaye",
    "rupaya": "rupaye", "kastamar": "customer", "prophit": "profit", "aj": "aaj",
    "saf": "saaf", "maigi": "maggi", "ata": "aata", "chaval": "chawal", "nai": "nayi",
    "naya": "naya", "nae": "naye", "becha": "becha", "bikri": "bikri", "stak": "stock",
    "stok": "stock", "kilo": "kilo", "gram": "gram", "pis": "piece", "pees": "piece",
}


def _roman_aliases(t: str) -> str:
    return " ".join(_DEVA_ALIASES.get(w, w) for w in t.split())


# ------------------------------------------------------------------ text cleanup


def _numbers(t: str) -> str:
    """Spoken numbers to digits: 'paanch sau' -> 500, 'do hazaar' -> 2000, 'dedh' -> 1.5.
    A number word becomes a digit only when a unit, money word or multiplier follows, so
    'kar do' stays a verb."""
    for word, value in _FRACTIONS.items():
        t = re.sub(rf"\b{word}\b", value, t)
    words = "|".join(sorted(_NUM_WORDS, key=len, reverse=True))
    t = re.sub(rf"\b({words}) (?={_NUM_FOLLOW})",
               lambda m: f"{_NUM_WORDS[m.group(1)]} ", t)
    # "5 sau" -> 500, "2 hazaar 5 sau" -> 2500, a bare "sau" -> 100.
    mult = "|".join(_MULT)

    def times(m: re.Match[str]) -> str:
        return str(int(float(m.group(1)) * _MULT[m.group(2)]))

    t = re.sub(rf"\b(\d+(?:\.\d+)?) ({mult})\b", times, t)
    t = re.sub(r"\b(\d+)000 (\d{1,3})\b(?! ?(?:" + _UNITS_RE + r")\b)",
               lambda m: str(int(m.group(1)) * 1000 + int(m.group(2))), t)
    t = re.sub(rf"(?<![\d.]) ?\b({mult})\b", lambda m: f" {_MULT[m.group(1)]}", t)
    return t


def _clean(text: str) -> str:
    deva = bool(re.search(r"[ऀ-ॿ]", text))
    t = _deva_to_roman(text).lower()
    if deva:
        t = _roman_aliases(re.sub(r"[^\w.\s]", " ", t))
    t = re.sub(r"(\d),(\d)", r"\1\2", t)  # 1,000 -> 1000
    t = t.replace("₹", " rs ").replace("/-", " rs ")
    t = re.sub(r"[^\w.\s]", " ", t)
    t = re.sub(r"\s+", " ", t).strip()
    t = _numbers(t)
    t = re.sub(rf"\b{_CURRENCY} (\d+(?:\.\d+)?)", r"\1 rupees", t)  # rs 45 -> 45 rupees
    t = re.sub(r"(\d)(kg|g|l|ml|rs)\b", r"\1 \2", t)  # 2kg -> 2 kg
    return re.sub(r"\s+", " ", t).strip()


def _title(words: list[str]) -> str | None:
    return " ".join(w.capitalize() for w in words) or None


def _content_words(t: str) -> list[str]:
    """Name-like words: no fillers, no numbers, and no unit word -- except a one-letter
    one not after a number, so "2 kg" drops "kg" but "Parle G" keeps its "G"."""
    out: list[str] = []
    prev = ""
    for w in t.split():
        is_num = bool(re.fullmatch(r"[\d.]+", w))
        is_unit = w in _UNIT_WORDS and (len(w) > 1 or bool(re.fullmatch(r"[\d.]+", prev)))
        if not is_num and not is_unit and w not in _FILLER:
            out.append(w)
        prev = w
    return out


def _name_before(text: str, particles: str) -> str | None:
    """The words just before a particle: "ramesh kumar ko 500" -> "Ramesh Kumar"."""
    m = re.search(rf"((?:[a-z]+ ){{0,2}}[a-z]+) (?:{particles})\b", text)
    if not m:
        return None
    words = [w for w in m.group(1).split() if w not in _FILLER]
    return _title(words[-2:])


def _price(t: str) -> tuple[str | None, str | None]:
    """A price said with a money word, and the unit it is 'per' if one follows."""
    m = re.search(rf"(\d+(?:\.\d+)?) ?{_CURRENCY}\b(?: ?(?:per|ka|ki|ke|prati|/|ek|1))?"
                  rf"(?: ({_UNITS_RE})\b)?", t)
    if not m:
        return None, None
    return m.group(1), _UNIT_WORDS.get(m.group(2) or "")


def _amount(t: str) -> str | None:
    price, _ = _price(t)
    if price:
        return price
    m = re.search(r"(\d+(?:\.\d+)?)", t)
    return m.group(1) if m else None


def _phone(t: str) -> str | None:
    digits = "".join(re.findall(r"\d", t))
    return digits[-10:] if len(digits) >= 10 else None


# ------------------------------------------------------------------ bill lines

_STOP_NAME = r"(?:aur|and|ka|ki|ke|ko|se|cash|upi|online|udhaar|udhar|bill|rupees|plus)"


def _lines(t: str) -> list[dict[str, Any]]:
    """'2 kg basmati rice aur 1 packet maggi' / 'chawal 2 kilo 50 rupees kilo'.
    A price is taken only when said with rupees, and only for the line it follows."""
    lines: list[dict[str, Any]] = []
    name_re = rf"((?:(?!{_STOP_NAME}\b)[a-z]+ ?){{1,3}})"
    price_re = rf"(?: ?(?:at|@)? ?(\d+(?:\.\d+)?) ?{_CURRENCY}\b(?: ?(?:per|ka|ki|ke|/))?" \
               rf"(?: ?(?:{_UNITS_RE})\b)?)?"
    qty_first = re.compile(rf"(\d+(?:\.\d+)?) ?({_UNITS_RE})?\b ?{name_re}{price_re}")
    for m in qty_first.finditer(t):
        words = [w for w in m.group(3).split() if w not in _FILLER]
        if not words:
            continue
        lines.append({"name": _title(words), "qty": m.group(1),
                      "unit": _UNIT_WORDS.get(m.group(2) or ""), "price": m.group(4)})
    if lines:
        return lines
    name_first = re.compile(rf"{name_re}(\d+(?:\.\d+)?) ?({_UNITS_RE})\b{price_re}")
    for m in name_first.finditer(t):
        words = [w for w in m.group(1).split() if w not in _FILLER]
        if not words:
            continue
        lines.append({"name": _title(words), "qty": m.group(2),
                      "unit": _UNIT_WORDS.get(m.group(3)), "price": m.group(4)})
    return lines


def _sale(t: str) -> dict[str, Any] | None:
    lines = _lines(t)
    if not lines:
        return None
    settlement = ("CREDIT" if re.search(r"\b(udhaar|udhar|udaar|baad mein|credit)\b", t)
                  else "DIGITAL" if re.search(r"\b(upi|online|gpay|phonepe|paytm)\b", t)
                  else "CASH")
    name = _name_before(t, "ka bill|ke liye|ka|ke|ki|ko")
    if not name:
        # "Ramesh 2 kg chawal": a name said before the first quantity.
        lead = re.match(r"([a-z ]+?) \d", t)
        if lead:
            name = _title(_content_words(lead.group(1))[-2:])
    item_names = {ln["name"].lower() for ln in lines}
    if name and (name.lower() in item_names
                 or any(name.lower() in n or n in name.lower() for n in item_names)):
        name = None
    return {"lines": lines, "customer_name": name, "settlement": settlement}


# ------------------------------------------------------------------ forms


def _customer_fields(t: str) -> dict[str, Any]:
    phone = _phone(t)
    words = _content_words(t)
    return {"customer_name": _title(words[:3]), "phone": phone}


def _item_fields(t: str) -> dict[str, Any]:
    price, per_unit = _price(t)
    stock_m = re.search(rf"(\d+(?:\.\d+)?) ?(?:{_UNITS_RE})? ?stock\b", t) or \
        re.search(r"\bstock (?:hai |me |mein )?(\d+(?:\.\d+)?)", t)
    # A unit after a number ("2 kg"), or a spelled-out one anywhere -- never a lone
    # letter like the "G" in "Parle G".
    unit_m = re.search(rf"\d ?({_UNITS_RE})\b", t) or re.search(
        r"\b(kilo|kg|litre|liter|packet|pack|pcs|piece|dozen|darjan|box|dabba)\b", t)
    unit = per_unit or (_UNIT_WORDS.get(unit_m.group(1)) if unit_m else None)
    if price is None:
        bare = re.search(r"(\d+(?:\.\d+)?)", re.sub(r"\d+(?:\.\d+)? ?\w* ?stock", "", t))
        price = bare.group(1) if bare else None
    lead = re.split(r"\d", t, maxsplit=1)[0]
    name = _title(_content_words(lead)[:4]) or _title(_content_words(t)[:3])
    return {"item_name": name, "price": price, "unit": unit,
            "stock": stock_m.group(1) if stock_m else None}


def understand_form(form: str, transcript: str) -> dict[str, Any]:
    """Fields for one form (CUSTOMER / ITEM / SALE) from what was said."""
    t = _clean(transcript)
    if form == "CUSTOMER":
        return {"intent": "ADD_CUSTOMER", "reply": None, **_customer_fields(t)}
    if form == "ITEM":
        return {"intent": "ADD_ITEM", "reply": None, **_item_fields(t)}
    sale = _sale(t) or {"lines": [], "customer_name": _title(_content_words(t)[:2]),
                        "settlement": "CASH"}
    return {"intent": "SALE", "reply": None, **sale}


# ------------------------------------------------------------------ chat commands


def understand(transcript: str) -> dict[str, Any]:
    """One typed command from a transcript, in the same shape as the Gemini path."""
    t = _clean(transcript)
    cmd: dict[str, Any] = {"intent": "UNKNOWN", "reply": None}

    def done(intent: str, reply: str, **fields: Any) -> dict[str, Any]:
        cmd.update(fields, intent=intent, reply=reply)
        return cmd

    if _YES.match(t):
        return done("YES", "Theek hai.")
    if _NO.match(t):
        return done("NO", "Theek hai.")
    # Refused tasks: only their kind is decided here; the words said back are the app's
    # (interpret._blocked_say), in Hinglish.
    if re.search(r"\b(profit|munafa|munafe)\b", t):
        return done("BLOCKED", "", blocked="PROFIT")
    if re.search(r"\bcredit limit\b|\budhaar (ki )?(seema|limit)\b", t):
        return done("BLOCKED", "", blocked="CREDIT_LIMIT")
    if re.search(r"\b(user|users|helper|helpers)\b", t):
        return done("BLOCKED", "", blocked="USERS")
    if re.search(r"\b(void|delete|mitao|mita do|mitana|hatao|hata do|hatana|hatani|"
                 r"cancel karo)\b", t):
        return done("BLOCKED", "", blocked="EDIT_ENTRY",
                    customer_name=_name_before(t, "ka|ki|ke|ko|wala|wali"))

    wants_add = re.search(_ADD_VERB, t)
    if wants_add and re.search(r"\b(customer|grahak|party)\b", t):
        return done("ADD_CUSTOMER", "Ji, naya customer jod raha hun.", **_customer_fields(t))
    if wants_add and re.search(r"\b(item|saman|product)\b", t):
        return done("ADD_ITEM", "Ji, naya item jod raha hun.", **_item_fields(t))

    # C2 (D-067): a reminder draft; the figures and the text come from the ledger code.
    if re.search(r"\b(yaad|yad)\b.*\b(dilao|dila|dilana|dilaiye|karao)\b|"
                 r"\b(reminder|tagada|takaza|tagaada)\b", t):
        return done("REMIND_CUSTOMER", "Ji, message taiyaar karta hun.",
                    customer_name=_name_before(t, "ko|ka|ki|ke"))
    if re.search(r"\b(khata|hisaab|hisab)\b.*\b(clear|saaf|band|khatam|settle)\b", t):
        return done("CLEAR_KHATA", "Ji, khata clear karne ki taiyari.",
                    customer_name=_name_before(t, "ka|ki|ke"))
    if re.search(r"\b(balance|baaki|baki|bakaya|kitna dena|kitna lena|kitne paise)\b", t):
        return done("ASK_BALANCE", "Ji, abhi dekhta hun.",
                    customer_name=_name_before(t, "ka|ki|ke|ko|pe|par"))
    week = re.search(
        r"\b(hafte|hafta|haphte|haphta|week|vik|saptah|"
        r"(?:7|sat|saat|seven) (?:din|dinon|days))\b", t)
    if week and re.search(r"\b(bikri|sale|sales|becha|kamai|hisaab|hisab)\b", t):
        last = re.search(r"\b(pichh?a?l[ea]|last)\b", t)
        return done("ASK_SALES_TODAY", "Ji, hisaab dekhta hun.",
                    # "pichhle 7 din" are the days up to today: this week.
                    day="LAST_WEEK" if last and " " not in week.group(1) else "WEEK")
    if re.search(r"\b(aaj|today|kal|yesterday)\b.*"
                 r"\b(bikri|sale|sales|becha|kamai|hisaab|hisab)\b", t):
        yesterday = re.search(r"\b(kal|yesterday)\b", t) is not None
        return done("ASK_SALES_TODAY", "Ji, hisaab dekhta hun.",
                    day="YESTERDAY" if yesterday else "TODAY")
    if re.search(r"\bstock\b", t) and not re.search(r"\d", t):
        name = _name_before(t, "ka|ki|ke") or _title(_content_words(t)[:3])
        return done("ASK_STOCK", "Ji, stock dekhta hun.", item_name=name)
    if re.search(r"\bkhata\b.*\b(dikhao|kholo|open|batao)\b", t):
        return done("SHOW_KHATA", "Ji, khata khol raha hun.",
                    customer_name=_name_before(t, "ka|ki|ke"))

    amount = _amount(t)
    is_udhaar = re.search(r"\b(udhaar|udhar|udaar|credit|baad mein|likh do|likho)\b", t)
    paid = re.search(r"\b(mile|mila|mil gaye|mil gaya|jama|payment|diye|de diye|chukaye|"
                     r"chukaya|wapas|lautaye|received|paid)\b", t)
    has_goods = re.search(rf"\b(bill|{_UNITS_RE})\b", t)
    if amount and paid and not is_udhaar and not has_goods:
        method = "DIGITAL" if re.search(r"\b(upi|online|gpay|phonepe|paytm)\b", t) else "CASH"
        return done("PAYMENT", "Ji, payment likh raha hun.", amount=amount, method=method,
                    customer_name=_name_before(t, "se|ne|ka|ki"))
    if amount and is_udhaar and not has_goods:
        return done("UDHAAR", "Ji, udhaar likh raha hun.", amount=amount,
                    customer_name=_name_before(t, "ko|ka|ke|ki|ne|pe|par"))

    sale = _sale(t)
    if sale:
        who = sale["customer_name"]
        return done("SALE", f"Ji, {who + ' ka ' if who else ''}bill bana raha hun.", **sale)

    m = re.search(r"\b(\w+) (?:dikhao|kholo|open|pe jao|par jao|screen)\b", t)
    if m and m.group(1) in _SCREENS:
        return done("OPEN_SCREEN", "Ji, khol raha hun.", screen=_SCREENS[m.group(1)])

    return done("UNKNOWN",
                "Basic mode (AI key set nahi hai): seedhi command boliye, jaise "
                "'Ramesh ko 500 udhaar', 'Ramesh se 200 mile', 'Ramesh ka balance', "
                "'2 kg chawal 50 rupaye kilo ka bill', 'naya customer Suresh', "
                "'naya item Maggi 15 rupaye packet'.")

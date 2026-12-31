from dataclasses import dataclass, replace

from .runtime import MLX


@dataclass(frozen=True)
class Route:
    code: str
    name: str
    engine: str
    token: str | None
    pack: str | None = None
    note: str | None = None


MLX_ONLY = ("whisper-tiny", "qwen", "nano", "ultra")
ENGINES = (
    "parakeet",
    "tinyasr",
    "whisper",
    "whisper-cpu",
    "omni",
) + (MLX_ONLY if MLX else ())

MODES = {"fast": "tinyasr", "quality": "ultra" if MLX else "parakeet"}
_NANO = frozenset(
    ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]
)
# https://huggingface.co/mlx-community/parakeet-tdt-0.6b-v3
_PARAKEET = frozenset(
    [
        "en",
        "es",
        "fr",
        "de",
        "bg",
        "hr",
        "cs",
        "da",
        "nl",
        "et",
        "fi",
        "el",
        "hu",
        "it",
        "lv",
        "lt",
        "mt",
        "pl",
        "pt",
        "ro",
        "sk",
        "sl",
        "sv",
        "ru",
        "uk",
    ]
)

# Ranked entries retain distinct ISO 639-3 identifiers even when an engine
# uses a broader language label or an unconditioned multilingual model.
_RANKED = """
eng|en|English
cmn|zh|Mandarin Chinese
hin|hi|Hindi
spa|es|Spanish
arb|ar|Standard Arabic
fra|fr|French
ben|bn|Bengali
por|pt|Portuguese
ind|id|Indonesian
urd|ur|Urdu
rus|ru|Russian
deu|de|Standard German
jpn|ja|Japanese
pcm|pcm|Nigerian Pidgin
arz|arz|Egyptian Arabic
mar|mr|Marathi
vie|vi|Vietnamese
tel|te|Telugu
swh|sw|Swahili
hau|ha|Hausa
tur|tr|Turkish
pnb|pnb|Western Punjabi
tgl|tl|Tagalog
tam|ta|Tamil
yue|yue|Yue Chinese
wuu|wuu|Wu Chinese
pes|fa|Iranian Persian
kor|ko|Korean
amh|am|Amharic
tha|th|Thai
jav|jv|Javanese
ita|it|Italian
guj|gu|Gujarati
kan|kn|Kannada
apc|apc|Levantine Arabic
apd|apd|Sudanese Arabic
yor|yo|Yoruba
bho|bho|Bhojpuri
cjy|cjy|Jinyu Chinese
nan|nan|Min Nan Chinese
pol|pl|Polish
mya|my|Burmese
arq|arq|Algerian Arabic
hak|hak|Hakka Chinese
lin|ln|Lingala
ary|ary|Moroccan Arabic
ory|or|Odia
mal|ml|Malayalam
hsn|hsn|Xiang Chinese
snd|sd|Sindhi
pan|pa|Eastern Punjabi
sun|su|Sunda
ibo|ig|Igbo
prs|prs|Dari
npi|ne|Nepali
swc|swc|Congo Swahili
uzn|uz|Northern Uzbek
ukr|uk|Ukrainian
zlm|ms|Malay
skr|skr|Saraiki
zul|zu|Zulu
aec|aec|Sa’idi Arabic
pbu|pbu|Northern Pashto
gaz|om|West Central Oromo
nld|nl|Dutch
som|so|Somali
asm|as|Assamese
ron|ro|Romanian
gan|gan|Gan Chinese
pbt|pbt|Southern Pashto
"""

# Whisper's complete language vocabulary, including its historical jw token.
_WHISPER = """
en|english|eng
zh|chinese|cmn
de|german|deu
es|spanish|spa
ru|russian|rus
ko|korean|kor
fr|french|fra
ja|japanese|jpn
pt|portuguese|por
tr|turkish|tur
pl|polish|pol
ca|catalan|cat
nl|dutch|nld
ar|arabic|arb
sv|swedish|swe
it|italian|ita
id|indonesian|ind
hi|hindi|hin
fi|finnish|fin
vi|vietnamese|vie
he|hebrew|heb
uk|ukrainian|ukr
el|greek|ell
ms|malay|zlm
cs|czech|ces
ro|romanian|ron
da|danish|dan
hu|hungarian|hun
ta|tamil|tam
no|norwegian|nor
th|thai|tha
ur|urdu|urd
hr|croatian|hrv
bg|bulgarian|bul
lt|lithuanian|lit
la|latin|lat
mi|maori|mri
ml|malayalam|mal
cy|welsh|cym
sk|slovak|slk
te|telugu|tel
fa|persian|pes
lv|latvian|lav
bn|bengali|ben
sr|serbian|srp
az|azerbaijani|aze
sl|slovenian|slv
kn|kannada|kan
et|estonian|est
mk|macedonian|mkd
br|breton|bre
eu|basque|eus
is|icelandic|isl
hy|armenian|hye
ne|nepali|npi
mn|mongolian|mon
bs|bosnian|bos
kk|kazakh|kaz
sq|albanian|sqi
sw|swahili|swh
gl|galician|glg
mr|marathi|mar
pa|punjabi|pan
si|sinhala|sin
km|khmer|khm
sn|shona|sna
yo|yoruba|yor
so|somali|som
af|afrikaans|afr
oc|occitan|oci
ka|georgian|kat
be|belarusian|bel
tg|tajik|tgk
sd|sindhi|snd
gu|gujarati|guj
am|amharic|amh
yi|yiddish|yid
lo|lao|lao
uz|uzbek|uzn
fo|faroese|fao
ht|haitian creole|hat
ps|pashto|pus
tk|turkmen|tuk
nn|nynorsk|nno
mt|maltese|mlt
sa|sanskrit|san
lb|luxembourgish|ltz
my|myanmar|mya
bo|tibetan|bod
tl|tagalog|tgl
mg|malagasy|mlg
as|assamese|asm
tt|tatar|tat
haw|hawaiian|haw
ln|lingala|lin
ha|hausa|hau
jw|javanese|jav
su|sundanese|sun
yue|cantonese|yue
"""

# Pack names are the published TinyASR model stems; tokens are native codes.
_PACKS = {
    "en-ru-uk": "en ru uk",
    "zh": "zh",
    "hi-mr-ur": "hi mr ur",
    "en-es-it-pt": "es it pt",
    "ar": "ar",
    "fr-de": "fr de",
    "bn": "bn",
    "id-ms": "id ms",
    "ja": "ja",
    "vi": "vi",
    "ta-te-kn-ml": "ta te kn ml",
    "tr-az": "tr az",
    "yue": "yue",
    "fa": "fa",
    "ko": "ko",
    "am": "am",
    "th-lo": "th lo",
    "gu-bn-pa-si-or-as": "gu pa si or as",
    "pl-cs-sk": "pl cs sk",
    "my": "my",
    "uz": "uz",
    "nl-sv-no-da-is-af": "nl sv no da is af",
    "ro-sq": "ro sq",
    "be": "be",
    "bg-sr-hr-bs-sl-mk": "bg sr hr bs sl mk",
    "el": "el",
    "he": "he",
    "hu-fi-et": "hu fi et",
    "ka-hy": "ka hy",
    "kk-ky": "kk ky",
    "lt-lv": "lt lv",
    "mn": "mn",
    "tg": "tg",
    "tk": "tk",
    "tt-ba": "tt ba",
    "en-km": "km",
}
_TINY = {code: pack for pack, codes in _PACKS.items() for code in codes.split()}

_QWEN = {
    "en": "English",
    "zh": "Chinese",
    "yue": "Cantonese",
    "ar": "Arabic",
    "de": "German",
    "fr": "French",
    "es": "Spanish",
    "pt": "Portuguese",
    "id": "Indonesian",
    "it": "Italian",
    "ko": "Korean",
    "ru": "Russian",
    "th": "Thai",
    "vi": "Vietnamese",
    "ja": "Japanese",
    "tr": "Turkish",
    "hi": "Hindi",
    "ms": "Malay",
    "nl": "Dutch",
    "sv": "Swedish",
    "da": "Danish",
    "fi": "Finnish",
    "pl": "Polish",
    "cs": "Czech",
    "tl": "Filipino",
    "fa": "Persian",
    "el": "Greek",
    "ro": "Romanian",
    "hu": "Hungarian",
    "mk": "Macedonian",
}
_OMNI_ISO = {
    "eng",
    "cmn",
    "hin",
    "spa",
    "arb",
    "fra",
    "ben",
    "por",
    "ind",
    "urd",
    "rus",
    "deu",
    "jpn",
    "pcm",
    "arz",
    "mar",
    "vie",
    "tel",
    "swh",
    "hau",
    "tur",
    "pnb",
    "tgl",
    "tam",
    "yue",
    "kor",
    "amh",
    "tha",
    "jav",
    "ita",
    "guj",
    "kan",
    "apc",
    "apd",
    "yor",
    "bho",
    "nan",
    "pol",
    "mya",
    "arq",
    "hak",
    "lin",
    "ary",
    "ory",
    "mal",
    "snd",
    "pan",
    "sun",
    "ibo",
    "skr",
    "zul",
    "aec",
    "pbu",
    "nld",
    "som",
    "asm",
    "ron",
    "pbt",
}
# These map to a broader entry in Meta's published language list.
_OMNI_BROAD = {"gaz": "Oromo", "npi": "Nepali", "uzn": "Uzbek", "pes": "Persian"}
_REGIONAL_CHINESE = {"wuu", "cjy", "hsn", "gan", "nan"}

# On paired FLEURS recordings Omni made fewer character errors than Whisper.
_PREFER_OMNI = {"sw", "ha", "jv", "yo", "ln", "sd", "ne", "so"}


def _normal(value: str) -> str:
    return " ".join(
        value.strip()
        .casefold()
        .replace("_", " ")
        .replace("-", " ")
        .replace("’", "'")
        .split()
    )


_entries = []
_by_code = {}
_aliases = {}
_whisper_tokens = {}
for row in _RANKED.strip().splitlines():
    iso3, code, name = row.split("|")
    entry = {"code": code, "name": name, "iso3": iso3, "rank": len(_entries) + 1}
    _entries.append(entry)
    _by_code[code] = entry
    _aliases[_normal(code)] = code
    _aliases[_normal(iso3)] = code
    _aliases[_normal(name)] = code

for row in _WHISPER.strip().splitlines():
    token, name, iso3 = row.split("|")
    code = "jv" if token == "jw" else token
    _whisper_tokens[code] = token
    if code not in _by_code:
        entry = {"code": code, "name": name.title(), "iso3": iso3, "rank": None}
        _entries.append(entry)
        _by_code[code] = entry
    for alias in (token, name, iso3):
        _aliases[_normal(alias)] = code

# TinyASR includes languages not in Whisper's vocabulary.
for code, name, iso3 in [
    ("ky", "Kyrgyz", "kir"),
    ("ba", "Bashkir", "bak"),
    ("ckb", "Central Kurdish", "ckb"),
    ("kmr", "Northern Kurdish", "kmr"),
]:
    if code not in _by_code:
        entry = {"code": code, "name": name, "iso3": iso3, "rank": None}
        _entries.append(entry)
        _by_code[code] = entry
        for alias in (code, name, iso3):
            _aliases[_normal(alias)] = code

for alias, code in {
    "hinglish": "hi",
    "mandarin": "zh",
    "mandarin chinese": "zh",
    "standard arabic": "ar",
    "standard german": "de",
    "farsi": "fa",
    "iranian persian": "fa",
    "cantonese": "yue",
    "filipino": "tl",
    "punjabi": "pa",
    "panjabi": "pa",
    "western panjabi": "pnb",
    "eastern panjabi": "pa",
    "burmese": "my",
    "odia": "or",
    "oriya": "or",
    "sundanese": "su",
    "sunda": "su",
    "javanese": "jv",
    "valencian": "ca",
    "flemish": "nl",
    "haitian": "ht",
    "letzeburgesch": "lb",
    "pushto": "ps",
    "moldavian": "ro",
    "moldovan": "ro",
    "sinhalese": "si",
    "castilian": "es",
    "pashto": "ps",
    "saidi arabic": "aec",
    "shanghainese": "wuu",
    "ku": "ckb",
    "kurdish": "ckb",
    "sorani": "ckb",
    "kurmanji": "kmr",
    "zho": "zh",
    "ara": "ar",
    "fas": "fa",
    "msa": "ms",
    "swa": "sw",
    "nep": "ne",
    "uzb": "uz",
    "orm": "om",
    "nb": "no",
}.items():
    _aliases[_normal(alias)] = code


def _route(entry: dict, engine: str) -> Route | None:
    code, name, iso3 = entry["code"], entry["name"], entry["iso3"]
    note = None
    token = None
    pack = None
    if engine in ("parakeet", "ultra"):
        if code not in _PARAKEET:
            return None
        note = "Parakeet detects the language automatically; it cannot be forced."
    elif engine == "nano":
        if code not in _NANO:
            return None
        token = code
    elif engine in ("whisper-tiny", "whisper-cpu"):
        if code != "en":
            return None
        token = "en"
    elif engine == "tinyasr":
        token = {"ckb": "ku-Sorani", "kmr": "ku-Kurmanji", "prs": "fa"}.get(code, code)
        pack = "ku" if code in ("ckb", "kmr") else _TINY.get(token)
        if not pack:
            return None
        if code == "prs":
            note = "Uses the Persian pack; Dari is not separately conditioned."
        elif code in ("ar", "fa", "ms", "pa", "uz", "no"):
            note = "Uses the model’s broad language label, not a region-specific model."
    elif engine == "whisper":
        token = _whisper_tokens.get(code)
        if not MLX and code == "yue":
            return None
        if not MLX and iso3 in _REGIONAL_CHINESE:
            token = "zh"
            note = (
                "Whisper base uses a broad Chinese label, not a dialect-specific model."
            )
        if code in ("prs", "swc"):
            token = {"prs": "fa", "swc": "sw"}[code]
            note = "Uses a broad related language label; this regional variety is not separately conditioned."
        if token is None:
            return None
        if code in ("ar", "fa", "ms", "pa", "uz", "sw", "ne", "ps", "zh"):
            note = "Uses Whisper’s broad language label, not a region-specific model."
    elif engine == "qwen":
        token = _QWEN.get(code)
        if iso3 in _REGIONAL_CHINESE:
            token = "Chinese"
            note = "Uses Qwen’s broad Chinese label; no dialect-specific conditioning is available."
        elif code in ("zh", "ar", "fa", "ms", "tl"):
            note = "Uses Qwen’s broad language label, not a region-specific model."
        if token is None:
            return None
    elif engine == "omni":
        if iso3 not in _OMNI_ISO and iso3 not in _OMNI_BROAD:
            return None
        note = "Omnilingual is a shared, unconditioned multilingual model; the language cannot be forced."
        if iso3 in _OMNI_BROAD:
            note += f" Coverage is listed as broad {_OMNI_BROAD[iso3]}, not this regional variety."
        if iso3 == "hak":
            note += " Hakka recognition was poor on the evaluation clip. Verify against the audio."
    else:
        return None
    return Route(code, name, engine, token, pack, note)


def resolve(
    language: str = "en", model: str | None = None, *, mode: str | None = None
) -> Route:
    if mode is not None:
        if mode not in MODES:
            raise ValueError("unknown mode: choose fast or quality")
        if model is not None:
            raise ValueError("choose either --mode or --model, not both")
    if not isinstance(language, str) or not language.strip():
        raise ValueError("language must be a non-empty language name or code")
    if model is not None and (not isinstance(model, str) or model not in ENGINES):
        raise ValueError(f"unknown model: {model}")
    if _normal(language) == "auto":
        engine = model or "whisper"
        if engine not in ("parakeet", "ultra", "whisper", "qwen", "nano", "omni"):
            raise ValueError(f"{engine} does not support automatic language selection")
        note = (
            "Language is detected automatically."
            if engine != "omni"
            else "Omnilingual is a shared, unconditioned multilingual model."
        )
        if mode:
            note = (
                "Automatic detection uses Whisper. Set -l to apply a mode preference."
            )
        token = "auto" if engine == "nano" else None
        return Route("auto", "Automatic", engine, token, note=note)
    code = _aliases.get(_normal(language))
    if code is None:
        raise ValueError(f"unknown language: {language}")
    entry = _by_code[code]
    if model is not None:
        route = _route(entry, model)
        if route is None:
            raise ValueError(f"{model} does not support {entry['name']}")
        return route
    if mode is None:
        return _default_route(entry)
    preferred = MODES[mode]
    route = _route(entry, preferred)
    if route is not None:
        return route
    route = _default_route(entry)
    note = f"{preferred} has no route for {route.name}. Using {route.engine}."
    return replace(route, note=f"{note} {route.note}" if route.note else note)


def _default_route(entry: dict) -> Route:
    code = entry["code"]
    if code == "en":
        return _route(entry, "nano" if MLX else "parakeet")
    if code in _PREFER_OMNI:
        return _route(entry, "omni")
    for engine in ("tinyasr", "whisper", "qwen", "omni"):
        if engine not in ENGINES:
            continue
        route = _route(entry, engine)
        if route is not None:
            return route
    raise ValueError(f"no model supports {entry['name']}")


def languages(*, mode: str | None = None, ranked: bool = False) -> list[dict]:
    result = []
    for entry in _entries:
        if ranked and entry["rank"] is None:
            continue
        route = resolve(entry["code"], mode=mode)
        result.append(
            {**entry, "engine": route.engine, "pack": route.pack, "note": route.note}
        )
    return result

#!/usr/bin/env python3
import argparse
import json
import re
import sqlite3
import unicodedata
import urllib.request
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path

USDA_DATASETS = {
    "foundation": (
        1,
        "https://fdc.nal.usda.gov/fdc-datasets/FoodData_Central_foundation_food_json_2026-10-29.zip",
    ),
    "survey": (
        2,
        "https://fdc.nal.usda.gov/fdc-datasets/FoodData_Central_survey_food_json_2024-10-31.zip",
    ),
    "sr_legacy": (
        3,
        "https://fdc.nal.usda.gov/fdc-datasets/FoodData_Central_sr_legacy_food_json_2018-04.zip",
    ),
}

COFID_SOURCE = 4
COFID_URL = "https://assets.publishing.service.gov.uk/media/60538b91e90e07527df82ae4/McCance_Widdowsons_Composition_of_Foods_Integrated_Dataset_2021..xlsx"

NUTRIENT_IDS = {
    "calories": (1008, 2048, 2047),
    "protein": (1003,),
    "carbs": (1005, 1050),
    "fat": (1004, 1085),
    "fiber": (1079, 2033),
    "sugar": (2000, 1063),
    "sodium": (1093,),
}

UNHELPFUL_PORTIONS = ("quantity not specified", "guideline amount")

EXCLUDED_PREFIXES = (
    "babyfood",
    "infant formula",
    "child formula",
    "toddler",
    "oil, industrial",
    "shortening, industrial",
    "shortening industrial",
)

SYNONYM_GROUPS = (
    ("oatmeal", "porridge"),
    ("eggplant", "aubergine"),
    ("zucchini", "courgette"),
    ("shrimp", "prawn", "prawns"),
    ("arugula", "rocket"),
    ("beets", "beetroot"),
    ("ground beef", "mince", "minced beef"),
    ("yogurt", "yoghurt"),
    ("lasagna", "lasagne"),
    ("whole wheat", "wholemeal"),
    ("baked potato", "jacket potato"),
    ("coffee latte", "flat white", "latte"),
    ("meat sauce", "bolognese"),
    ("soft drink", "fizzy drink", "soda"),
    ("cilantro", "coriander"),
    ("scallion", "spring onion"),
    ("bell pepper", "sweet pepper"),
    ("heavy cream", "double cream"),
    ("half and half", "single cream"),
    ("confectioners sugar", "icing sugar"),
    ("granulated sugar", "caster sugar"),
    ("all purpose flour", "plain flour"),
    ("milk reduced fat", "semi skimmed milk"),
    ("milk skim", "skimmed milk"),
    ("milk nonfat", "skimmed milk"),
    ("sweetcorn", "corn"),
    ("chickpeas", "garbanzo"),
    ("garbanzo", "chickpea", "chickpeas"),
    ("rutabaga", "swede"),
    ("cantaloupe", "melon"),
    ("popsicle", "ice lolly"),
)

XLSX_NS = {"s": "http://schemas.openxmlformats.org/spreadsheetml/2006/main"}
REL_ATTR = "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}id"


def singularize(word):
    if len(word) > 4 and word.endswith("ies"):
        return word[:-3] + "y"
    if len(word) > 4 and word.endswith("oes"):
        return word[:-2]
    if len(word) > 3 and word.endswith("s") and not word.endswith("ss"):
        return word[:-1]
    return word


def normalize_words(text):
    decomposed = unicodedata.normalize("NFKD", text.casefold())
    ascii_text = "".join(ch for ch in decomposed if not unicodedata.combining(ch))
    cleaned = ascii_text.replace("'", "").replace("\u2019", "")
    return re.findall(r"[a-z0-9]+", cleaned)


def build_search_name(name):
    raw_words = normalize_words(name)
    tokens = []
    seen = set()

    def add(word):
        if word and word not in seen:
            seen.add(word)
            tokens.append(word)

    for word in raw_words:
        add(word)
        add(singularize(word))

    joined = " ".join(tokens)
    for group in SYNONYM_GROUPS:
        normalized_group = [" ".join(normalize_words(term)) for term in group]
        if any(f" {term} " in f" {joined} " for term in normalized_group):
            for term in normalized_group:
                for word in term.split():
                    add(word)
                    add(singularize(word))

    return " ".join(tokens)


def should_exclude(name):
    lower = name.casefold().strip()
    return not lower or lower.startswith(EXCLUDED_PREFIXES)


def round_value(value, digits=2):
    if value is None:
        return None
    clamped = max(0.0, float(value))
    return round(clamped, digits)


def extract_usda_nutrients(rows):
    amounts = {}
    for row in rows:
        nutrient = row.get("nutrient")
        nutrient_id = nutrient.get("id") if isinstance(nutrient, dict) else row.get("nutrientId")
        amount = row.get("amount")
        if amount is None:
            amount = row.get("value")
        if nutrient_id is not None and amount is not None:
            amounts[nutrient_id] = amount

    result = {}
    for key, ids in NUTRIENT_IDS.items():
        value = next((amounts[nid] for nid in ids if nid in amounts), None)
        result[key] = round_value(value, 1 if key in ("calories", "sodium") else 2)
    return result


def clean_portion_name(name):
    return name.replace(", NFS", "").replace("NLEA serving", "serving").strip()


def extract_usda_portion_name(row):
    description = (row.get("portionDescription") or "").strip()
    if description:
        if description.casefold().startswith(UNHELPFUL_PORTIONS):
            return None
        return clean_portion_name(description)
    unit = ((row.get("measureUnit") or {}).get("name") or "").strip()
    if unit == "RACC":
        return None
    modifier = (row.get("modifier") or "").strip()
    parts = [part for part in ("" if unit == "undetermined" else unit, modifier) if part]
    if not parts:
        return None
    amount = row.get("amount") or row.get("value") or 1
    return clean_portion_name(f"{amount:g} {' '.join(parts)}")


def extract_usda_portions(rows):
    grams_by_name = {}
    ordered = sorted(rows, key=lambda row: row.get("sequenceNumber") or len(rows))
    for row in ordered:
        name = extract_usda_portion_name(row)
        grams = row.get("gramWeight") or 0
        if name and grams > 0:
            name = name.replace("\t", " ").replace("\n", " ").strip()
            grams_by_name.setdefault(name, round(float(grams), 1))
            if len(grams_by_name) >= 12:
                break
    return "\n".join(f"{name}\t{grams:g}" for name, grams in grams_by_name.items())


def load_usda_zip(path, source_id):
    with zipfile.ZipFile(path) as archive:
        json_name = next(name for name in archive.namelist() if name.endswith(".json"))
        payload = json.loads(archive.read(json_name))
    foods = next(iter(payload.values()))
    records = []
    for item in foods:
        name = (item.get("description") or "").strip()
        if should_exclude(name):
            continue
        nutrients = extract_usda_nutrients(item.get("foodNutrients") or [])
        if all(nutrients[k] is None for k in ("calories", "protein", "carbs", "fat")):
            continue
        records.append((
            source_id,
            str(item["fdcId"]),
            name,
            build_search_name(name),
            nutrients["calories"],
            nutrients["protein"],
            nutrients["carbs"],
            nutrients["fat"],
            nutrients["fiber"],
            nutrients["sugar"],
            nutrients["sodium"],
            extract_usda_portions(item.get("foodPortions") or []),
        ))
    return records


def parse_cofid_number(raw):
    if raw is None:
        return None
    text = str(raw).strip()
    if not text or text in ("N", "*", "-"):
        return None
    if text == "Tr":
        return 0.0
    text = text.strip("()")
    try:
        return float(text)
    except ValueError:
        return None


def read_xlsx_sheet(archive, shared_strings, target):
    root = ET.fromstring(archive.read(target))
    rows = []
    for row_el in root.findall(".//s:sheetData/s:row", XLSX_NS):
        cells = {}
        for cell in row_el.findall("s:c", XLSX_NS):
            ref = cell.attrib.get("r", "")
            col = "".join(ch for ch in ref if ch.isalpha())
            cell_type = cell.attrib.get("t")
            value_el = cell.find("s:v", XLSX_NS)
            if value_el is None or value_el.text is None:
                continue
            value = value_el.text
            if cell_type == "s":
                value = shared_strings[int(value)]
            cells[col] = value
        rows.append(cells)
    return rows


def load_cofid_xlsx(path):
    with zipfile.ZipFile(path) as archive:
        shared_strings = []
        if "xl/sharedStrings.xml" in archive.namelist():
            shared_root = ET.fromstring(archive.read("xl/sharedStrings.xml"))
            for item in shared_root.findall("s:si", XLSX_NS):
                shared_strings.append("".join(t.text or "" for t in item.findall(".//s:t", XLSX_NS)))
        workbook = ET.fromstring(archive.read("xl/workbook.xml"))
        rels = {
            rel.attrib["Id"]: rel.attrib["Target"]
            for rel in ET.fromstring(archive.read("xl/_rels/workbook.xml.rels"))
        }
        targets = {}
        for sheet in workbook.findall(".//s:sheet", XLSX_NS):
            sheet_name = sheet.attrib["name"]
            if sheet_name in ("1.3 Proximates", "1.4 Inorganics"):
                targets[sheet_name] = "xl/" + rels[sheet.attrib[REL_ATTR]].lstrip("/")

        proximates = read_xlsx_sheet(archive, shared_strings, targets["1.3 Proximates"])
        inorganics = read_xlsx_sheet(archive, shared_strings, targets["1.4 Inorganics"])

    sodium_by_code = {}
    for row in inorganics[3:]:
        code = (row.get("A") or "").strip()
        if code:
            sodium_by_code[code] = round_value(parse_cofid_number(row.get("H")), 1)

    records = []
    for row in proximates[3:]:
        code = (row.get("A") or "").strip()
        name = (row.get("B") or "").strip()
        if not code or should_exclude(name):
            continue
        calories = parse_cofid_number(row.get("M"))
        if calories is None:
            kilojoules = parse_cofid_number(row.get("N"))
            if kilojoules is not None:
                calories = kilojoules / 4.184
        protein = parse_cofid_number(row.get("J"))
        fat = parse_cofid_number(row.get("K"))
        carbs = parse_cofid_number(row.get("L"))
        sugar = parse_cofid_number(row.get("Q"))
        fiber = parse_cofid_number(row.get("Z"))
        if fiber is None:
            fiber = parse_cofid_number(row.get("Y"))
        sodium = sodium_by_code.get(code)
        if all(v is None for v in (calories, protein, carbs, fat)):
            continue
        records.append((
            COFID_SOURCE,
            code,
            name,
            build_search_name(name),
            round_value(calories, 1),
            round_value(protein, 2),
            round_value(carbs, 2),
            round_value(fat, 2),
            round_value(fiber, 2),
            round_value(sugar, 2),
            sodium,
            "",
        ))
    return records


def download_datasets(input_dir):
    input_dir.mkdir(parents=True, exist_ok=True)
    for name, (_, url) in USDA_DATASETS.items():
        dest = input_dir / f"{name}.zip"
        if not dest.exists():
            urllib.request.urlretrieve(url, dest)
    cofid_dest = input_dir / "cofid_2021.xlsx"
    if not cofid_dest.exists():
        urllib.request.urlretrieve(COFID_URL, cofid_dest)


def write_database(output_path, records):
    output_path.parent.mkdir(parents=True, exist_ok=True)
    if output_path.exists():
        output_path.unlink()
    conn = sqlite3.connect(output_path)
    conn.execute("PRAGMA page_size = 4096")
    conn.execute("PRAGMA journal_mode = OFF")
    conn.execute("PRAGMA synchronous = OFF")
    conn.execute("""
        CREATE TABLE foods (
            id INTEGER PRIMARY KEY,
            source INTEGER NOT NULL,
            external_id TEXT NOT NULL,
            name TEXT NOT NULL,
            search_name TEXT NOT NULL,
            calories REAL,
            protein REAL,
            carbs REAL,
            fat REAL,
            fiber REAL,
            sugar REAL,
            sodium REAL,
            portions TEXT NOT NULL
        )
    """)
    conn.execute("""
        CREATE VIRTUAL TABLE foods_fts USING fts5(
            search_name,
            content='foods',
            content_rowid='id',
            tokenize='unicode61 remove_diacritics 2'
        )
    """)
    conn.executemany(
        """
        INSERT INTO foods (
            source, external_id, name, search_name,
            calories, protein, carbs, fat, fiber, sugar, sodium, portions
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        records,
    )
    conn.execute("INSERT INTO foods_fts(foods_fts) VALUES ('rebuild')")
    conn.execute("INSERT INTO foods_fts(foods_fts) VALUES ('optimize')")
    conn.execute("ANALYZE")
    conn.commit()
    conn.execute("VACUUM")
    conn.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--input-dir", type=Path, default=Path("/tmp/food-datasets"))
    parser.add_argument(
        "--output",
        type=Path,
        default=Path("ios/ConceptualFitness/Nutrition/foods.sqlite"),
    )
    parser.add_argument("--download", action="store_true")
    args = parser.parse_args()

    if args.download:
        download_datasets(args.input_dir)

    records = []
    for name, (source_id, _) in USDA_DATASETS.items():
        records.extend(load_usda_zip(args.input_dir / f"{name}.zip", source_id))
    records.extend(load_cofid_xlsx(args.input_dir / "cofid_2021.xlsx"))

    write_database(args.output, records)
    size_mb = args.output.stat().st_size / (1024 * 1024)
    print(f"Wrote {len(records)} foods to {args.output} ({size_mb:.2f} MB)")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Sum unique compressed blobs and estimate storage and egress cost.

Storage counts each digest once. Egress counts each image on its own:
a shared blob that two images pull is stored once and transferred twice.
One GB is 1000^3 bytes, the unit GitHub uses when it bills storage.
"""

import json
import sys
from decimal import Decimal, InvalidOperation, ROUND_HALF_UP
from pathlib import Path

PRICE_DATE = "2026-11-30"
INDEX_TYPES = {
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
}
IMAGE_TYPES = {
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
}


def fail(message):
    print(message, file=sys.stderr)
    raise SystemExit(1)


def load_json(path):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError):
        fail("manifesto sem tamanho")


def is_index(doc):
    if not isinstance(doc, dict):
        return False
    media = doc.get("mediaType")
    if media in INDEX_TYPES:
        return True
    return "manifests" in doc and "layers" not in doc


def is_image(doc):
    if not isinstance(doc, dict):
        return False
    media = doc.get("mediaType")
    if media in IMAGE_TYPES:
        return True
    return "layers" in doc or "config" in doc


def parse_size(value):
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        return None
    return value


def image_blobs(doc):
    blobs = []
    config = doc.get("config")
    if not isinstance(config, dict):
        fail("manifesto sem tamanho")
    blobs.append(require_blob(config))
    layers = doc.get("layers")
    if not isinstance(layers, list):
        fail("manifesto sem tamanho")
    for layer in layers:
        if not isinstance(layer, dict):
            fail("manifesto sem tamanho")
        blobs.append(require_blob(layer))
    return blobs


def require_blob(obj):
    digest = obj.get("digest")
    size = parse_size(obj.get("size"))
    if not isinstance(digest, str) or not digest.startswith("sha256:") or size is None:
        fail("manifesto sem tamanho")
    hexpart = digest[len("sha256:") :]
    if len(hexpart) != 64 or any(char not in "0123456789abcdef" for char in hexpart):
        fail("manifesto sem tamanho")
    return digest, size


def platform_name(desc):
    platform = desc.get("platform") if isinstance(desc, dict) else None
    if not isinstance(platform, dict):
        return None
    system = platform.get("os")
    arch = platform.get("architecture")
    if not isinstance(system, str) or not isinstance(arch, str):
        return None
    if system == "" or arch == "":
        return None
    variant = platform.get("variant")
    if isinstance(variant, str) and variant != "":
        return f"{system}/{arch}/{variant}"
    return f"{system}/{arch}"


def child_path(directory, digest):
    if not isinstance(digest, str) or not digest.startswith("sha256:"):
        fail("manifesto sem tamanho")
    return directory / digest[len("sha256:") :]


def walk(directory, path, depth):
    if depth > 4:
        fail("manifesto sem tamanho")
    doc = load_json(path)
    if is_index(doc):
        blobs = []
        platforms = []
        manifests = doc.get("manifests")
        if not isinstance(manifests, list):
            fail("manifesto sem tamanho")
        for desc in manifests:
            if not isinstance(desc, dict):
                fail("manifesto sem tamanho")
            name = platform_name(desc)
            if name is not None and not name.startswith("unknown/"):
                platforms.append(name)
            digest = desc.get("digest")
            if not isinstance(digest, str):
                continue
            nested = child_path(directory, digest)
            if not nested.is_file():
                fail(f"manifesto ausente: {digest}")
            nested_doc = load_json(nested)
            if is_image(nested_doc):
                blobs.extend(image_blobs(nested_doc))
            elif is_index(nested_doc):
                nested_blobs, nested_platforms = walk(directory, nested, depth + 1)
                blobs.extend(nested_blobs)
                platforms.extend(nested_platforms)
            # Atestado e outros descritores não entram no tamanho.
        return blobs, platforms
    if is_image(doc):
        return image_blobs(doc), []
    fail("manifesto sem tamanho")


def unique_bytes(blobs, sizes):
    total = 0
    seen = set()
    for digest, size in blobs:
        previous = sizes.get(digest)
        if previous is not None and previous != size:
            fail(f"digest com tamanhos diferentes: {digest}")
        sizes[digest] = size
        if digest in seen:
            continue
        seen.add(digest)
        total += size
    return total


def money(value):
    quantized = value.quantize(Decimal("0.01"), rounding=ROUND_HALF_UP)
    return f"{quantized:.2f}"


def plain(value):
    return format(value, "f")


def parse_rate(key, value):
    try:
        number = Decimal(value)
    except InvalidOperation:
        fail(f"tarifas inválidas: {key}")
    if number < 0:
        fail(f"tarifas inválidas: {key}")
    return number


def load_costs(path):
    storage = Decimal("0")
    egress = Decimal("0")
    pulls = 0
    team = Decimal("15")
    seen = set()
    text = Path(path).read_text(encoding="utf-8")
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].strip()
        if line == "":
            continue
        if "=" not in line:
            fail("tarifas inválidas")
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        if key not in (
            "STORAGE_USD_PER_GB_MONTH",
            "EGRESS_USD_PER_GB",
            "PULLS_PER_MONTH",
            "DOCKER_TEAM_ANNUAL_USD_PER_USER_MONTH",
        ):
            fail(f"tarifas inválidas: {key}")
        if key in seen:
            fail(f"tarifas inválidas: {key}")
        seen.add(key)
        if key == "PULLS_PER_MONTH":
            if not value.isdigit():
                fail("tarifas inválidas: PULLS_PER_MONTH")
            pulls = int(value)
            continue
        number = parse_rate(key, value)
        if key == "STORAGE_USD_PER_GB_MONTH":
            storage = number
        elif key == "EGRESS_USD_PER_GB":
            egress = number
        else:
            team = number
    return storage, egress, pulls, team, seen


def gb_of(nbytes):
    value = Decimal(nbytes) / (Decimal(1000) ** 3)
    return f"{value.quantize(Decimal('0.000000001'), rounding=ROUND_HALF_UP):.9f}"


def command_children(path):
    doc = load_json(path)
    if is_index(doc):
        manifests = doc.get("manifests")
        if not isinstance(manifests, list):
            fail("manifesto sem tamanho")
        for desc in manifests:
            if not isinstance(desc, dict):
                fail("manifesto sem tamanho")
            digest = desc.get("digest")
            if isinstance(digest, str) and digest != "":
                print(digest)
        return
    if is_image(doc):
        image_blobs(doc)
        return
    # Descritor que não é imagem (atestado, por exemplo) não tem filhos.


def command_sum(directory, images_path, costs_path):
    storage_rate = Decimal("0")
    egress_rate = Decimal("0")
    pulls = 0
    team = Decimal("15")
    overrides = set()
    if costs_path is not None:
        storage_rate, egress_rate, pulls, team, overrides = load_costs(costs_path)

    sizes = {}
    image_rows = []
    egress_bytes = 0
    for raw in Path(images_path).read_text(encoding="utf-8").splitlines():
        if raw.strip() == "":
            continue
        ref, manifest = raw.split("\t", 1)
        blobs, platforms = walk(directory, manifest, 0)
        image_sizes = {}
        image_bytes = unique_bytes(blobs, image_sizes)
        for digest, size in image_sizes.items():
            previous = sizes.get(digest)
            if previous is not None and previous != size:
                fail(f"digest com tamanhos diferentes: {digest}")
            sizes[digest] = size
        if platforms:
            platform_text = ",".join(sorted(set(platforms)))
        else:
            platform_text = "desconhecida"
        image_rows.append((ref, image_bytes, platform_text))
        egress_bytes += image_bytes * pulls

    storage_bytes = sum(sizes.values())
    storage_gb = Decimal(storage_bytes) / (Decimal(1000) ** 3)
    egress_gb = Decimal(egress_bytes) / (Decimal(1000) ** 3)
    storage_cost = storage_gb * storage_rate
    egress_cost = egress_gb * egress_rate
    custom_rates = "STORAGE_USD_PER_GB_MONTH" in overrides or "EGRESS_USD_PER_GB" in overrides
    if custom_rates and (storage_rate != 0 or egress_rate != 0):
        rate_note = True
    else:
        rate_note = False

    for ref, image_bytes, platform_text in image_rows:
        print(f"imagem: {ref} bytes={image_bytes} plataformas={platform_text}")
    print(f"blobs únicos: {len(sizes)}, {storage_bytes} bytes")
    print(f"armazenamento: {storage_bytes} bytes ({gb_of(storage_bytes)} GB decimal)")
    print(f"custo armazenamento/mês: US$ {money(storage_cost)}")
    print(
        f"egresso/mês: {egress_bytes} bytes, US$ {money(egress_cost)} ({pulls} pulls por imagem)"
    )
    print(f"preços consultados em {PRICE_DATE}")
    if rate_note:
        print(
            "tarifas: "
            f"STORAGE_USD_PER_GB_MONTH={plain(storage_rate)} "
            f"EGRESS_USD_PER_GB={plain(egress_rate)}"
        )
        print(
            f"ghcr: na consulta de {PRICE_DATE} o container é gratuito; "
            "a tarifa acima é a do arquivo"
        )
    else:
        print(
            "ghcr: armazenamento e transferência de container gratuitos; "
            "muda com aviso de 1 mês"
        )
    print(
        f"comparação: Docker Team anual US$ {plain(team)} por usuário/mês "
        "(assento, não é o armazenamento)"
    )
    print(
        "aviso: apagar uma tag não reduz este número até o garbage collector do registry"
    )
    print("pronto: relatório")


def main(argv):
    if len(argv) == 3 and argv[1] == "children":
        command_children(argv[2])
        return
    if len(argv) >= 2 and argv[1] == "sum":
        directory = None
        images = None
        costs = None
        args = argv[2:]
        index = 0
        while index < len(args):
            item = args[index]
            if item == "--dir" and index + 1 < len(args):
                directory = Path(args[index + 1])
                index += 2
                continue
            if item == "--images" and index + 1 < len(args):
                images = Path(args[index + 1])
                index += 2
                continue
            if item == "--costs" and index + 1 < len(args):
                costs = Path(args[index + 1])
                index += 2
                continue
            fail("uso: report_sum.py children ARQUIVO | sum --dir DIR --images ARQUIVO [--costs ARQUIVO]")
        if directory is None or images is None:
            fail("uso: report_sum.py children ARQUIVO | sum --dir DIR --images ARQUIVO [--costs ARQUIVO]")
        command_sum(directory, images, costs)
        return
    fail("uso: report_sum.py children ARQUIVO | sum --dir DIR --images ARQUIVO [--costs ARQUIVO]")


if __name__ == "__main__":
    main(sys.argv)

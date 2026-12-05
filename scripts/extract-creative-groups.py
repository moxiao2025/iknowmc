#!/usr/bin/env python3
"""
从本地 Minecraft 客户端 jar 中解析创造模式物品栏分组。

Minecraft 的创造模式标签页内容写在 CreativeModeTabs.class 里，
这里读取字节码中的物品字段引用，生成 id -> 中文分组 的映射：
    scripts/creative-groups.json

依赖：
    python -m pip install jawa

示例：
    python scripts/extract-creative-groups.py `
        --jar "D:\\MC\\PCL\\.minecraft\\versions\\26.3-Fabric 0.20.1\\26.3-Fabric 0.20.1.jar"
"""

import argparse
import io
import json
import re
import sys
import zipfile
from pathlib import Path

try:
    from jawa.cf import ClassFile
except ImportError:
    sys.exit("缺少 jawa，请先运行：python -m pip install jawa")

ROOT = Path(__file__).resolve().parent.parent

TABS = {
    "BUILDING_BLOCKS": ("building_blocks", "建筑方块"),
    "COLORED_BLOCKS": ("colored_blocks", "彩色方块"),
    "NATURAL_BLOCKS": ("natural_blocks", "自然方块"),
    "FUNCTIONAL_BLOCKS": ("functional_blocks", "功能方块"),
    "REDSTONE_BLOCKS": ("redstone_blocks", "红石方块"),
    "TOOLS_AND_UTILITIES": ("tools_and_utilities", "工具与实用物品"),
    "COMBAT": ("combat", "战斗"),
    "FOOD_AND_DRINKS": ("food_and_drinks", "食物与饮品"),
    "INGREDIENTS": ("ingredients", "原材料"),
    "SPAWN_EGGS": ("spawn_eggs", "生成蛋"),
    "OP_BLOCKS": ("op_blocks", "管理员用品"),
}
SKIP = {"HOTBAR", "SEARCH", "INVENTORY"}
COLORS = ["white", "light_gray", "gray", "black", "brown", "red", "orange", "yellow",
          "lime", "green", "cyan", "light_blue", "blue", "purple", "magenta", "pink"]
ALIAS = {
    "DYED_TERRACOTTA": "terracotta",
    "DYED_BUNDLE": "bundle",
    "DYED_CANDLE": "candle",
    "DYED_SHULKER_BOX": "shulker_box",
    "WOOL_STAIRS": "wool_stairs",
    "WOOL_SLAB": "wool_slab",
    "CONCRETE_STAIRS": "concrete_stairs",
    "CONCRETE_SLAB": "concrete_slab",
    "CONCRETE_POWDER": "concrete_powder",
    "GLAZED_TERRACOTTA": "glazed_terracotta",
    "STAINED_GLASS": "stained_glass",
    "STAINED_GLASS_PANE": "stained_glass_pane",
}
COPPER_STATES = ["", "exposed_", "weathered_", "oxidized_"]
COPPER_WAXED = ["waxed_", "waxed_exposed_", "waxed_weathered_", "waxed_oxidized_"]


def load_ids(path):
    text = Path(path).read_text(encoding="utf-8")
    text = re.sub(r"^[\s\S]*?window\.MC_DATA\.\w+\s*=\s*", "", text)
    text = re.sub(r";\s*$", "", text)
    return {item["id"] for item in json.loads(text)}


def build_parser(jar_path):
    with zipfile.ZipFile(jar_path) as jar:
        data = jar.read("net/minecraft/world/item/CreativeModeTabs.class")

    cf = ClassFile(io.BytesIO(data))
    bsm = [a for a in cf.attributes if a.name.value == "BootstrapMethods"][0]
    methods = {m.name.value: m for m in cf.methods}

    def field_ref(index):
        c = cf.constants.get(index)
        return c.class_.name.value, c.name_and_type.name.value, c.name_and_type.descriptor.value

    def indy_lambda(index):
        c = cf.constants.get(index)
        b = bsm.table[c.bootstrap_method_attr_index]
        mh = cf.constants.get(b.bootstrap_args[1])
        return mh.reference.name_and_type.name.value

    current = None
    lambdas = {}
    for ins in methods["bootstrap"].code.disassemble():
        if ins.mnemonic == "getstatic":
            cls, name, _desc = field_ref(ins.operands[0].value)
            if cls.endswith("CreativeModeTabs") and (name in TABS or name in SKIP):
                current = name
        elif ins.mnemonic == "invokedynamic":
            c = cf.constants.get(ins.operands[0].value)
            b = bsm.table[c.bootstrap_method_attr_index]
            sam = cf.constants.get(b.bootstrap_args[0])
            sam_desc = getattr(getattr(sam, "descriptor", None), "value", "")
            if "ItemDisplayParameters" in sam_desc and "Output;" in sam_desc and current:
                lambdas[current] = indy_lambda(ins.operands[0].value)

    return cf, methods, lambdas


def expand(name, desc, item_ids):
    base = name.lower()
    out = []
    if "ColorCollection" in desc:
        base = ALIAS.get(name, base)
        for color in COLORS:
            candidate = f"{color}_{base}"
            if candidate in item_ids:
                out.append(candidate)
        return out
    if "WeatheringCopperCollection" in desc:
        for prefix in COPPER_STATES + COPPER_WAXED:
            candidate = f"{prefix}{base}"
            if candidate in item_ids:
                out.append(candidate)
        return out
    if base in item_ids:
        return [base]
    return out


def fallback(item_id):
    if item_id in ("potion", "splash_potion", "lingering_potion", "suspicious_stew", "ominous_bottle"):
        return "food_and_drinks"
    if item_id == "tipped_arrow":
        return "combat"
    if item_id in ("enchanted_book", "written_book", "writable_book", "filled_map", "goat_horn",
                   "firework_rocket", "knowledge_book"):
        return "tools_and_utilities"
    if item_id.endswith("_map"):
        return "tools_and_utilities"
    if item_id.endswith("_spawn_egg"):
        return "spawn_eggs"
    if "dry_grass" in item_id:
        return "natural_blocks"
    if item_id in ("petrified_oak_slab", "cut_sandstone_slab"):
        return "building_blocks"
    if "copper" in item_id:
        if "bulb" in item_id or "lightning_rod" in item_id:
            return "redstone_blocks"
        if any(x in item_id for x in ("chest", "lantern", "chain", "golem_statue")):
            return "functional_blocks"
        return "building_blocks"
    return None


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--jar", default=r"D:\MC\PCL\.minecraft\versions\26.3-Fabric 0.20.1\26.3-Fabric 0.20.1.jar")
    parser.add_argument("--items", default=str(ROOT / "js/mcdata/items.js"))
    parser.add_argument("--blocks", default=str(ROOT / "js/mcdata/blocks.js"))
    parser.add_argument("--out", default=str(ROOT / "scripts/creative-groups.json"))
    args = parser.parse_args()

    item_ids = load_ids(args.items) | load_ids(args.blocks)
    cf, methods, lambdas = build_parser(args.jar)

    def field_ref(index):
        c = cf.constants.get(index)
        return c.class_.name.value, c.name_and_type.name.value, c.name_and_type.descriptor.value

    assigned = {}
    for tab, lambda_name in lambdas.items():
        if tab in SKIP:
            continue
        _key, title = TABS[tab]
        found = []
        for ins in methods[lambda_name].code.disassemble():
            if ins.mnemonic != "getstatic":
                continue
            cls, name, desc = field_ref(ins.operands[0].value)
            if cls.endswith("/Items") or cls.endswith("/Blocks"):
                found.extend(expand(name, desc, item_ids))
        for item_id in dict.fromkeys(found):
            if item_id in item_ids:
                assigned.setdefault(item_id, title)

    title_by_key = {v[0]: v[1] for v in TABS.values()}
    for item_id in sorted(item_ids - set(assigned)):
        key = fallback(item_id)
        if key:
            assigned[item_id] = title_by_key[key]

    # 铜灯泡和避雷针在原版属于红石类，优先于功能方块
    for item_id in assigned:
        if "copper" in item_id and ("bulb" in item_id or "lightning_rod" in item_id):
            assigned[item_id] = "红石方块"

    output = {
        "groups": [{"key": key, "title": title} for key, title in TABS.values()],
        "items": assigned,
    }
    Path(args.out).write_text(json.dumps(output, ensure_ascii=False, indent=2), encoding="utf-8")

    missing = sorted(item_ids - set(assigned))
    print(f"创造模式分组：{len(assigned)}/{len(item_ids)}，输出 {args.out}")
    if missing:
        print("未分组：", ", ".join(missing[:50]))


if __name__ == "__main__":
    main()

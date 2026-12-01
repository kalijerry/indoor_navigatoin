#!/usr/bin/env python3
"""CI 门闸：仓库里不许出现本品牌（HPASS）以外的商家 / 品牌名。

测试场地一律写中性代号（「门店 A」「办公室」「10 月门店」），不写真实商家名。
扫描工作树中已跟踪及未忽略的新文件的路径和文本内容；命中就列出位置并以非零退出。

名单是黑名单（零售 / 商超 / 商场 / 连锁餐饮及室内定位友商等品牌），
iOS、ARKit、Android、GitHub、Cloudflare 这类平台和依赖名是技术名词，不在名单里。
要加名字直接往 BRANDS 里加；英文按整词、不分大小写匹配，中文按子串匹配。

用法：python3 tools/brand_check.py [仓库根目录]
"""
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

BRANDS = [
    # 英国商超 / 零售
    "Tesco", "Sainsbury", "Sainsburys", "Sainsbury's", "Asda", "Morrisons", "Waitrose",
    "Lidl", "Aldi", "Ocado", "Marks & Spencer", "Marks and Spencer", "M&S", "John Lewis",
    "Argos", "Currys", "B&Q", "Primark", "Harrods", "Selfridges", "Iceland Foods",
    "Holland & Barrett", "Superdrug", "Wilko", "Poundland", "Booths",
    # 国际商超 / 零售
    "Walmart", "Wal-Mart", "Costco", "Carrefour", "Auchan", "Kroger", "Safeway",
    "Whole Foods", "Trader Joe's", "Target Corporation", "IKEA", "Decathlon", "Uniqlo",
    "Muji", "Zara", "H&M", "Sephora", "Watsons", "7-Eleven", "FamilyMart", "Family Mart",
    "Lawson", "AEON", "Metro AG", "Hema", "Freshippo", "Yonghui", "RT-Mart",
    "Westfield", "Starbucks", "McDonald's", "McDonalds", "KFC", "Burger King", "Pret A Manger",
    # 室内定位友商
    "Oriient", "IndoorAtlas", "Navigine", "Pointr", "Situm", "Mapsted", "Inpixon", "Quuppa",
    "Polestar", "Steerpath", "Estimote", "Navisens", "Senion", "Infsoft", "GipsTech", "Ubudu",
    # 中文
    "乐购", "特易购", "森宝利", "阿斯达", "维特罗斯", "沃尔玛", "家乐福", "好市多", "开市客",
    "麦德龙", "欧尚", "大润发", "永辉", "盒马", "华润万家", "物美", "山姆会员", "宜家",
    "迪卡侬", "优衣库", "无印良品", "屈臣氏", "丝芙兰", "便利蜂", "全家便利", "罗森",
    "7-11", "711便利", "万达广场", "万象城", "银泰", "大悦城", "苏宁", "国美",
    "星巴克", "麦当劳", "肯德基", "瑞幸",
]

SELF = Path(__file__).resolve()


def _pattern() -> re.Pattern[str]:
    parts = []
    for b in BRANDS:
        esc = re.escape(b)
        if b.isascii():
            # 整词：前后不能紧挨字母或数字（alDi、calDirs 这类标识符不算）
            parts.append(rf"(?<![A-Za-z0-9]){esc}(?![A-Za-z0-9])")
        else:
            parts.append(esc)
    return re.compile("|".join(parts), re.IGNORECASE)


def main(root: str = ".") -> int:
    root_path = Path(root).resolve()
    files = subprocess.run(
        ["git", "-C", str(root_path), "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
        check=True, capture_output=True,
    ).stdout.decode().split("\0")
    pat = _pattern()
    hits: list[str] = []
    for rel in filter(None, files):
        path = root_path / rel
        if path.resolve() == SELF:
            continue
        try:
            data = path.read_bytes()
        except (FileNotFoundError, IsADirectoryError):
            continue
        for m in pat.finditer(rel):
            hits.append(f"{rel}: 文件名含「{m.group(0)}」")
        if b"\0" in data[:8192]:
            continue  # 二进制
        text = data.decode("utf-8", errors="replace")
        for lineno, line in enumerate(text.splitlines(), 1):
            for m in pat.finditer(line):
                hits.append(f"{rel}:{lineno}: 「{m.group(0)}」  {line.strip()[:120]}")
    if hits:
        print("发现本品牌以外的品牌名（测试场地请写「门店 A」这类中性代号）：")
        print("\n".join(hits))
        print(f"\n共 {len(hits)} 处。名单见 tools/brand_check.py。")
        return 1
    print("品牌名检查通过。")
    return 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))

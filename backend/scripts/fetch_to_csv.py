"""不依赖数据库：直接调官方接口拉取开奖，落成可被 import_history.py 导入的 CSV。

为什么需要它：部署服务器出口 IP 被官网 WAF 拦截（403/567），
而 CI（GitHub Actions runner）或本地机器能直连。用本脚本在可直连的机器上
拉取并写 CSV，服务器侧执行 import_history.py 幂等 upsert，全程不写随机兜底数据。

用法（在 backend/ 目录执行，无需 PostgreSQL）：

    python scripts/fetch_to_csv.py                      # 全部彩种，默认每彩种 1 页 × 30 期
    python scripts/fetch_to_csv.py --pages 3            # 首次铺量
    python scripts/fetch_to_csv.py --game ssq,dlt --out /tmp/h.csv

CSV 列与 export_history.py 一致：game_code,issue,draw_date,numbers_json,source
"""
from __future__ import annotations

import argparse
import csv
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.engine.config import GAMES  # noqa: E402
from app.services.official_fetcher import fetch_game  # noqa: E402

DEFAULT_OUT = Path("data/history_sync.csv")
FIELDS = ["game_code", "issue", "draw_date", "numbers_json", "source"]


def main() -> None:
    parser = argparse.ArgumentParser(description="从官方接口拉取开奖并导出 CSV（不写库）")
    parser.add_argument("--out", default=str(DEFAULT_OUT), help=f"输出路径（默认 {DEFAULT_OUT}）")
    parser.add_argument("--game", default="", help="仅处理指定彩种，逗号分隔，留空处理全部")
    parser.add_argument("--pages", type=int, default=1, help="官方接口页数（每页 30 期，默认 1）")
    parser.add_argument("--page-size", type=int, default=30, help="每页期数（默认 30）")
    args = parser.parse_args()

    games = [c for c in GAMES] if not args.game else [
        c.strip() for c in args.game.split(",") if c.strip() in GAMES
    ]
    if not games:
        print(f"未知彩种，可用：{', '.join(GAMES)}")
        sys.exit(1)

    rows: list[dict] = []
    failed: list[str] = []
    for code in games:
        name = GAMES[code].name
        try:
            records = fetch_game(code, pages=args.pages, page_size=args.page_size)
        except Exception as e:  # noqa: BLE001 - 单彩种失败不阻断其它彩种
            failed.append(f"{name}: {type(e).__name__}: {e}")
            print(f"[fetch] {name}: 失败 -> {e}")
            continue
        if not records:
            failed.append(f"{name}: 返回空数据")
            print(f"[fetch] {name}: 返回空数据")
            continue
        for rec in records:
            rows.append(
                {
                    "game_code": code,
                    "issue": rec.issue,
                    "draw_date": rec.draw_date.isoformat(),
                    "numbers_json": json.dumps(rec.numbers, ensure_ascii=False),
                    "source": rec.source,
                }
            )
        print(f"[fetch] {name}: {len(records)} 期（最新 {records[0].issue}）")

    if not rows:
        print("[fetch] 没有任何彩种取到数据，不生成 CSV")
        sys.exit(1)

    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    with out.open("w", encoding="utf-8-sig", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=FIELDS)
        writer.writeheader()
        for row in rows:
            writer.writerow(row)
    print(f"[fetch] 已写入 {len(rows)} 行 -> {out}")

    if failed:
        print("[fetch] 部分彩种失败：")
        for item in failed:
            print(f"  - {item}")
        sys.exit(1)


if __name__ == "__main__":
    main()

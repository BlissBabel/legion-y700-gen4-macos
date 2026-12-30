#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""One verified Android restore plan for the desktop wizard and the shell entry point."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

SCRIPTS = Path(__file__).resolve().parent
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))
import elden_gpt_carve as gpt
from elden_wizard.firehose import FIREHOSE_CANDIDATES, first_valid_firehose, read_firehose, stage_firehose_for_qdl


CONFIG = SCRIPTS.parent / "config/elden_config.toml"


def sha256(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def _program(root: ET.Element, label: str, file: Path, lun: int, start: int, count: int) -> None:
    if file.stat().st_size != count * gpt.SECTOR_SIZE:
        raise ValueError(f"Incorrect size for {file.name}")
    ET.SubElement(root, "program", label=label, filename=file.name, file_sector_offset="0",
                  SECTOR_SIZE_IN_BYTES=str(gpt.SECTOR_SIZE), physical_partition_number=str(lun),
                  start_sector=str(start), num_partition_sectors=str(count))


def _stage_gpt(root: ET.Element, stage: Path, raw: bytes, tail: bytes | None) -> None:
    info = gpt.inspect_lun0_gpt(raw)
    start = info["last_usable_lba"] + 1
    layout = {
        "sector_size": gpt.SECTOR_SIZE,
        "backup_header_lba": info["backup_lba"],
        "last_usable_lba": info["last_usable_lba"],
        "backup_gpt_start_lba": start,
        "backup_gpt_num_sectors": 5,
    }
    (stage / "layout_summary.json").write_text(json.dumps(layout, indent=2) + "\n", encoding="utf-8")
    if tail is not None:
        gpt.validate_backup_gpt(raw, tail, info)
        backup = stage / "gpt_backup0.bin"
        backup.write_bytes(tail)
        _program(root, "BackupGPT", backup, 0, start, 5)
    primary = stage / "gpt_main0.bin"
    primary.write_bytes(raw[:gpt.PRIMARY_GPT_BYTES])
    _program(root, "PrimaryGPT", primary, 0, 0, 6)


def stage_clean_gpt(stage: Path, primary: bytes, backup: bytes) -> Path:
    root = ET.Element("data")
    _stage_gpt(root, stage, *gpt.clean_stock_gpt_pair(primary, backup))
    xml = stage / "clean_gpt.xml"
    ET.indent(root)
    ET.ElementTree(root).write(xml, encoding="utf-8", xml_declaration=True)
    return xml


def stage_plan(stage: Path, slot: str, stock_boot: Path, gpt4: Path | None,
               primary: Path | None, backup: Path | None, boot_start: int | None = None) -> Path:
    if boot_start is None or gpt4 is not None:
        target = gpt.resolve_lun4_boot_geometry(slot=slot, gpt4_path=gpt4)
        if target["num_sectors"] != 24576:
            raise ValueError(f"Unexpected boot_{slot} partition size")
        boot_start = target["start_sector"]
    root = ET.Element("data")

    boot_name = f"boot_{slot}.img"
    shutil.copyfile(stock_boot, stage / boot_name)
    _program(root, f"boot_{slot}", stage / boot_name, 4, boot_start, 24576)
    if backup is not None and primary is None:
        raise ValueError("--gpt-backup requires --restore-gpt")
    if primary is not None:
        _stage_gpt(root, stage, primary.read_bytes(), backup.read_bytes() if backup else None)
    xml = stage / f"restore_boot_{slot}.xml"
    ET.indent(root)
    ET.ElementTree(root).write(xml, encoding="utf-8", xml_declaration=True)
    return xml


def execute_plan(xml: Path, *, config: Path, qdl: str, firehose: Path | None,
                 serial: str, flash: bool, run, gpt4: Path | None = None,
                 clean_source: tuple[bytes, bytes] | None = None) -> None:
    stage = xml.parent
    targets = ET.parse(xml).findall("program")
    verify = [sys.executable, str(SCRIPTS / "verify_release.py"), "--config", str(config),
              "--xml", str(xml)]
    if clean_source is not None:
        if [item.get("label") for item in targets] != ["BackupGPT", "PrimaryGPT"]:
            raise ValueError("清理任务只能写入本机 LUN0 尾表和主表。")
    else:
        verify.append("--allow-boot-a")
    if gpt4:
        verify.extend(["--gpt4", str(gpt4)])
    if len(targets) > 1:
        verify.append("--custom-gpt")
    run(verify)
    if firehose is None:
        if flash:
            raise ValueError("Missing Firehose loader")
        return

    loader = stage_firehose_for_qdl(firehose, stage, dry_run=False)
    args = ["-s", "ufs"]
    if clean_source is not None:
        args.append("-R")
    if serial:
        args.extend(["-S", serial])
    args.append(loader)
    readbacks = {}
    for entry in targets:
        item = entry.attrib
        address = f"{item['physical_partition_number']}/{item['start_sector']}"
        name = item["filename"]
        readback = stage / f"readback_{name}"
        readbacks[readback] = sha256(stage / name)
        args.extend(["write", address, name, "read", f"{address}+{item['num_partition_sectors']}", readback.name])
    run([qdl, "-n", *args], cwd=stage)
    if not flash:
        return
    if clean_source is not None:
        from elden_wizard.backup import read_lun0_pair
        with tempfile.TemporaryDirectory(dir=stage) as tmp:
            live = read_lun0_pair(Path(tmp), stage / loader, qdl, run)
        if live != clean_source:
            raise ValueError("本机分区表与确认页不符，请返回重新读取。")
    # qdl -n can create dummy readbacks. Only files produced by this write count.
    for path in readbacks:
        path.unlink(missing_ok=True)
    run([qdl, *args], cwd=stage)
    for path, digest in readbacks.items():
        if not path.is_file() or sha256(path) != digest:
            raise RuntimeError(f"{path.name} 回读 SHA-256 校验失败")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workdir", type=Path, default=os.getenv("ELDEN_WORKDIR", SCRIPTS.parent / "work"))
    parser.add_argument("--boot-img", type=Path, default=os.getenv("ELDEN_STOCK_BOOT"))
    parser.add_argument("--slot", choices=("a", "b"), default="a")
    parser.add_argument("--gpt4", type=Path)
    parser.add_argument("--boot-start-sector", type=int)
    parser.add_argument("--restore-gpt", type=Path)
    parser.add_argument("--gpt-backup", type=Path)
    parser.add_argument("--expected-rollback-index", type=lambda x: int(x, 0))
    parser.add_argument("--allow-stock-oem", action="store_true")
    parser.add_argument("--firehose", type=Path, default=os.getenv("ELDEN_FIREHOSE") or None)
    parser.add_argument("--serial", default=os.getenv("ELDEN_EDL_SERIAL", ""))
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    config = Path(os.getenv("ELDEN_CONFIG", CONFIG))
    work = args.workdir.resolve()
    work.mkdir(parents=True, exist_ok=True)
    fh = args.firehose
    if fh and not fh.is_file():
        fh = work / fh
        if not fh.is_file():
            raise FileNotFoundError(f"Firehose loader not found: {fh}")
    if not fh:
        fh = first_valid_firehose(work / name for name in FIREHOSE_CANDIDATES)
    else:
        read_firehose(fh)

    def run(cmd, **kwargs):
        subprocess.run(cmd, check=True, **kwargs)

    with tempfile.TemporaryDirectory(dir=work, prefix="restore-") as tmp:
        xml = stage_plan(Path(tmp), args.slot, args.boot_img or work / "boot.img", args.gpt4,
                         args.restore_gpt, args.gpt_backup, args.boot_start_sector)
        boot = xml.parent / f"boot_{args.slot}.img"
        verify_stock_boot(boot, config, args.allow_stock_oem, args.expected_rollback_index, run)
        qdl = shutil.which("qdl")
        if not qdl and not args.dry_run:
            raise FileNotFoundError("qdl")
        execute_plan(xml, config=config, qdl=qdl or "qdl", firehose=fh if qdl else None,
                     serial=args.serial, flash=not args.dry_run, run=run, gpt4=args.gpt4)
        if args.dry_run:
            loader = f" (loader: {fh.name})" if fh else ""
            print(f"[DRY-RUN PASS] Stock backup verified{loader}")
        else:
            print("PASS Stock Android restore verified by SHA-256 readback")


def verify_stock_boot(boot: Path, config: Path, allow_oem: bool | None, expected_rb: int | None, run) -> None:
    result = subprocess.run([sys.executable, str(SCRIPTS / "elden-sign-boot.py"), "inspect", str(boot)],
                            check=True, capture_output=True, text=True)
    info = json.loads(result.stdout)
    if allow_oem is None:
        allow_oem = not info["pubkey_matches_aosp_testkey"]
    issues = [it["code"] for it in info["issues"] if not (allow_oem and it["code"] == "pubkey_mismatch")]
    if issues or not info["signature_valid"] or not info["payload_hash_valid"]:
        hint = " (OEM backups require --allow-stock-oem)" if "pubkey_mismatch" in issues else ""
        raise ValueError(f"Stock boot AVB verification failed: {issues}{hint}")
    if expected_rb is not None and info["rollback_index"] != expected_rb:
        raise ValueError(f"Unexpected rollback_index {info['rollback_index']}")
    if not allow_oem and expected_rb is None:
        run([sys.executable, str(SCRIPTS / "verify_release.py"), "--config", str(config), "--boot-a", str(boot)])


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as exc:
        sys.exit(f"ERROR: {exc}")

"""Independent check of the final archives visible on Astra."""
import argparse
import re
from datetime import datetime, timezone
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="Local filesystem path to the SFTP destination")
    parser.add_argument("namespace", help="ArchiveNamespace from setup.ps1")
    parser.add_argument("since", help="Earliest acceptable backup start in ISO 8601 with timezone")
    parser.add_argument("bases", nargs="+", choices=("base1", "base2"))
    args = parser.parse_args()
    try:
        since = datetime.fromisoformat(args.since.replace("Z", "+00:00"))
        if since.utcoffset() is None:
            parser.error("since must include a timezone")
        pattern = re.compile(
            rf"{re.escape(args.namespace)}-(base[12])-(\d{{8}}T\d{{6}}Z)-([0-9a-f]{{32}})\.zip"
        )
        now = datetime.now(timezone.utc)
        runs = {}
        for path in args.directory.iterdir():
            match = pattern.fullmatch(path.name)
            if not match or path.is_symlink() or not path.is_file() or not path.stat().st_size:
                continue
            base, stamp, run_id = match.groups()
            started = datetime.strptime(stamp, "%Y%m%dT%H%M%SZ").replace(tzinfo=timezone.utc)
            if since <= started <= now:
                runs.setdefault(run_id, set()).add(base)
    except (OSError, ValueError) as error:
        print(f"UNKNOWN: {error}")
        return 2
    if any(set(args.bases) <= present for present in runs.values()):
        print("OK: all expected archives from one fresh run are present")
        return 0
    print("CRITICAL: no complete set of fresh archives found")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())

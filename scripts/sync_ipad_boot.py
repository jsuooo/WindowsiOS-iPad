#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Check or copy prepared WindowsiOS boot files over a trusted USB connection."""

import argparse
import asyncio
from contextlib import suppress
from pathlib import Path
from uuid import uuid4

from pymobiledevice3.exceptions import AfcFileNotFoundError, PyMobileDevice3Exception
from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.services.house_arrest import HouseArrestService
from pymobiledevice3.services.installation_proxy import InstallationProxyService

DOCUMENTS = "/Documents"
MACHINE = DOCUMENTS + "/Machines/Win11"
BUNDLE_ID = "me.ammaar.windowsios"
FIRMWARE = ("code.fd", "vars.fd")
DISKS = ("windows11.hvsparse", "windows11.img")
MIN_BYTES = dict.fromkeys(FIRMWARE, 1) | {"windows11.img": 64 << 20, "windows11.hvsparse": 32}
CHUNK_SIZE = 4 << 20


async def remote_file(files, path):
    with suppress(AfcFileNotFoundError):
        return await files.stat(path)
    return None


async def missing_files(files, directory):
    ready = set()
    for name, minimum in MIN_BYTES.items():
        info = await remote_file(files, f"{directory}/{name}")
        if info and info["st_ifmt"] == "S_IFREG" and info["st_size"] >= minimum:
            ready.add(name)
    missing = [(name,) for name in FIRMWARE if name not in ready]
    if ready.isdisjoint(DISKS):
        missing.append(DISKS)
    return missing


async def find_app(device, bundle_id):
    if bundle_id:
        return bundle_id
    apps = await InstallationProxyService(device).get_apps(application_type="User")
    matches = [app for app in apps if app == BUNDLE_ID or app.startswith(BUNDLE_ID + ".")]
    if len(matches) != 1:
        raise ValueError("Could not identify one WindowsiOS installation. Use --bundle-id with its signed bundle ID.")
    return matches[0]


def source_file(directory, alternatives):
    for name in alternatives:
        path = directory / name
        if not path.is_file():
            continue
        if path.stat().st_size < MIN_BYTES[name]:
            raise ValueError(f"{path} is smaller than the minimum boot file size.")
        if name == "windows11.hvsparse":
            with path.open("rb") as archive:
                if archive.read(8) != b"HVSPARSE":
                    raise ValueError(f"{path} is missing the HVSPARSE header.")
        return path
    return None


async def copy_missing(files, source, directory, alternatives):
    destination = f"{directory}/{source.name}"
    staging = f"{directory}/.{source.name}.{uuid4().hex}.upload"
    with source.open("rb") as stream:
        size = source.stat().st_size
        sent = 0
        try:
            handle = await files.fopen(staging, "w")
            try:
                last_percent = -1
                while chunk := stream.read(CHUNK_SIZE):
                    await files.fwrite(handle, chunk)
                    sent += len(chunk)
                    percent = sent * 100 // size
                    if percent != last_percent:
                        print(f"{source.name}  {percent:3d}%", flush=True)
                        last_percent = percent
            finally:
                await files.fclose(handle)
            if sent != size or (await files.stat(staging))["st_size"] != size:
                raise OSError(f"{source.name} changed or did not finish copying.")

            # AFC rename can replace a file, so recheck after the long upload.
            for name in alternatives:
                if await remote_file(files, f"{directory}/{name}") is not None:
                    raise FileExistsError(f"{name} appeared while copying to {directory}.")
            await files.rename(staging, destination)
        finally:
            # Only clean up the staging file owned by this transfer.
            with suppress(PyMobileDevice3Exception, OSError):
                await files.rm_single(staging, force=True)


async def run(args):
    if args.source_dir is not None and not args.source_dir.is_dir():
        raise ValueError(f"Source directory does not exist: {args.source_dir}")

    async with await create_using_usbmux(serial=args.udid, connection_type="USB", autopair=False) as device:
        if await device.get_value(key="DeviceClass") != "iPad":
            raise ValueError("Connect an iPad over USB or select it with --udid.")
        bundle_id = await find_app(device, args.bundle_id)
        print(f"{await device.get_value(key='ProductType')} (iPadOS {device.product_version}): {bundle_id}")
        async with await HouseArrestService.create(device, bundle_id, documents_only=True) as files:
            missing = await missing_files(files, MACHINE)
            if missing and not await missing_files(files, DOCUMENTS):
                print(f"Boot files ready in {DOCUMENTS}.")
                return 0
            if args.source_dir is not None and missing:
                sources = [(source_file(args.source_dir, names), names) for names in missing]
                for source, alternatives in sources:
                    if source is None:
                        continue
                    for name in alternatives:
                        if await remote_file(files, f"{MACHINE}/{name}") is not None:
                            raise FileExistsError(f"{name} already exists in {MACHINE}. Move that incomplete file in Files.")
                    for folder in (DOCUMENTS + "/Machines", MACHINE):
                        if not await files.isdir(folder):
                            await files.makedirs(folder)
                    await copy_missing(files, source, MACHINE, alternatives)
                missing = await missing_files(files, MACHINE)

            if missing:
                print(f"Still needed in {MACHINE}: " + ", ".join(" or ".join(names) for names in missing))
                return 1
            print(f"Boot files ready in {MACHINE}.")
            return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-dir", type=Path, help="copy missing files from this directory (default: check only)")
    parser.add_argument("--bundle-id", help="override the installed app's signed bundle identifier")
    parser.add_argument("--udid", help="choose an iPad if multiple Apple devices are connected")
    args = parser.parse_args()
    try:
        return asyncio.run(run(args))
    except (OSError, ValueError, PyMobileDevice3Exception) as error:
        parser.exit(2, f"{error}\n")


if __name__ == "__main__":
    raise SystemExit(main())

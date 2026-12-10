#!/usr/bin/env python3
"""Print the last urgent build named in an update feed, or nothing if there's none.

Usage: urgent-build.py <appcast.xml> [build]   (only that build's item, if given)
"""
import sys
import xml.etree.ElementTree as ET

SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def urgent_build(path, build=None):
    builds = []
    for item in ET.parse(path).iter("item"):
        marker = item.find(f"{SPARKLE}criticalUpdate")
        if marker is not None and build in (None, item.findtext(f"{SPARKLE}version")):
            builds.append(int(marker.get(f"{SPARKLE}version", "")))
    return max(builds, default=None)


if __name__ == "__main__":
    found = urgent_build(*sys.argv[1:])
    print("" if found is None else found)

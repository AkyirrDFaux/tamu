#!/usr/bin/env python3
"""Guard: every source file that reaches a versioned image is inside that target's version hash.

Card t_6c3b7cd5. `scripts/version.py` is the single source of the `YY.MM.DD.II` stamp, and a
change it does not see is a firmware change that flashes invisibly: the register keeps reporting
the old version, so the panel can carry a fix with nothing in the System block to tell it from the
bug. The blindness always has the same shape - a directory whose content compiles into the image
but is not in the target's `roots`/`files` list. That is how `firmware/src/Render` was missed
(t_2b56b62c), and how a Render-only fix shipped with the old stamp.

The guard derives the ESP-IDF image's source set from the BUILD's own description and then asks
version.py whether it hashes all of it:

  * `firmware/src/CMakeLists.txt` globs `src/**/*.*` into the one component and filters a few
    directories out (`src/Bootloader/` and `src/Test/` belong to their own images, and the CH32V
    device directories are not IDF sources at all). The component's file set is that glob minus
    those filters. Headers count: this tree's blocks are header-only, `Render/` arrives through
    the include graph alone, and the glob puts headers in `SRCS` all the same.
  * `idf_component.yml` asks for version RANGES, so the resolved component reaches the image from
    `managed_components/`, which is gitignored: `firmware/dependencies.lock` is the only tracked
    description of it and must be hashed, or a version bump moves the image and keeps the stamp.
  * every declared root/file of every firmware target must exist. A root that names no directory
    (a directory another branch has not merged yet) hashes nothing, so it must not stand in for
    coverage.

The CH32V (noneos-sdk) targets get the last point only: their `build_src_filter` selects whole
directories plus bootloader sources that compile to nothing without `BOOTLOADER_BUILD`, so a
filter-versus-hash comparison would be noise - the guard's claim would be false rather than the
tree. It checks what a reader could rely on.

Usage (from firmware/, no build needed):
  python3 test/native/version_roots_guard.py

Exit 0 = every input is hashed, 1 = at least one is not (each message names the file and the
target whose stamp would stay put).

RED: give the tree a `firmware/src/Render/BusStat.h` and the guard names it as compiled into
Tamu_v2_0A's component but unhashed; RED before this card's fix: `firmware/dependencies.lock` is
not in Tamu_v2_0A's `files`, so a resolved-component bump moves the image and keeps the stamp.
"""

import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
sys.path.insert(0, os.path.join(ROOT, "scripts"))

import version  # noqa: E402  - the tree's own stamp rules, not a copy of them

SRC = os.path.join(ROOT, "firmware", "src")
CMAKE = os.path.join(SRC, "CMakeLists.txt")
PLATFORMIO_INI = os.path.join(ROOT, "firmware", "platformio.ini")
COMPONENT_YML = os.path.join(SRC, "idf_component.yml")
DEPENDENCIES_LOCK = "firmware/dependencies.lock"

failures = []


def _rel(path):
    return os.path.relpath(path, ROOT)


def _walk(root):
    for dirpath, _dirs, filenames in os.walk(root):
        for name in filenames:
            yield os.path.join(dirpath, name)


def _hashed(target):
    return set(version._source_files(target))


def _cmake_component():
    """(glob dir, file set) for the ESP-IDF component: GLOB_RECURSE root minus EXCLUDE REGEX."""
    text = open(CMAKE).read()
    glob = re.search(r"GLOB_RECURSE\s+\S+\s+(\S+?)/\*\.\*", text)
    if not glob:
        raise SystemExit("FAIL %s: no GLOB_RECURSE <dir>/*.* to read the component's sources from"
                         % _rel(CMAKE))
    glob_dir = glob.group(1).replace("${CMAKE_SOURCE_DIR}", "firmware")
    filters = [re.compile(pattern) for pattern in
               re.findall(r"list\s*\(\s*FILTER\s+\S+\s+EXCLUDE\s+REGEX\s+(\S+)\s*\)", text)]
    kept = []
    for path in _walk(os.path.join(ROOT, glob_dir)):
        rel = _rel(path)
        # The CMake patterns are anchored like `.*src/Bootloader/.*`, so match them against the
        # repo-relative path: a filter that stopped covering a file shows up as a missing one here.
        if any(f.search(rel) for f in filters):
            continue
        kept.append(rel)
    return glob_dir, sorted(kept)


def _platformio_sections():
    sections, name = {}, None
    for line in open(PLATFORMIO_INI):
        header = re.match(r"\s*\[([^\]]+)\]\s*$", line)
        if header:
            name = header.group(1)
            sections[name] = []
        elif name is not None:
            sections[name].append(line)
    return {key: "".join(lines) for key, lines in sections.items()}


def _chain(env, sections):
    """The env itself first, then the sections it extends - so the env's own value wins."""
    queue, order = [env], []
    while queue:
        name = queue.pop(0)
        if name in order or name not in sections:
            continue
        order.append(name)
        for m in re.finditer(r"^\s*extends\s*=\s*(.+)$", sections[name], re.M):
            queue.extend(part.strip() for part in m.group(1).split(","))
    return order


def _env_option(env, option, sections):
    for name in _chain(env, sections):
        match = re.search(r"^\s*%s\s*=(.*)$" % re.escape(option), sections[name], re.M)
        if match:
            return match.group(1).strip()
    return None


def _check_declared_paths(target):
    """A root that names no directory hashes nothing - it must not stand in for coverage."""
    cfg = version.TARGETS[target]
    for root in cfg["roots"]:
        if not os.path.isdir(os.path.join(ROOT, root)):
            failures.append("%s: root %s does not exist, so it hashes nothing" % (target, root))
    for path in cfg["files"] + cfg["exclude"]:
        if not os.path.isfile(os.path.join(ROOT, path)):
            failures.append("%s: %s does not exist, so the hash cannot include it"
                            % (target, path))


def _check_component(target, glob_dir, component):
    hashed = _hashed(target)
    for rel in component:
        if rel not in hashed:
            failures.append("%s: %s is compiled into the image (src/CMakeLists.txt GLOB_RECURSE "
                            "%s/*.*) but the target does not hash it - a change there keeps the "
                            "stamp" % (target, rel, glob_dir))


def _check_resolved_dependencies(target):
    """A ranged dependency resolves outside the tree; the lock is the tracked description of it."""
    if not os.path.isfile(COMPONENT_YML):
        return None
    names = [m.group(1) for m in
             re.finditer(r"^\s+([\w./-]+)\s*:\s*[\"']?[\^~<>=]", open(COMPONENT_YML).read(), re.M)]
    external = [name for name in names if name != "idf"]
    if not external:
        return None
    if not os.path.isfile(os.path.join(ROOT, DEPENDENCIES_LOCK)):
        failures.append("%s: idf_component.yml asks for %s, whose sources are gitignored, but %s "
                        "does not exist - nothing describes the resolved component"
                        % (target, ", ".join(external), DEPENDENCIES_LOCK))
    elif DEPENDENCIES_LOCK not in version.TARGETS[target]["files"]:
        failures.append("%s: idf_component.yml resolves %s from outside the tree and %s is not "
                        "hashed - a dependency bump moves the image and keeps the stamp"
                        % (target, ", ".join(external), DEPENDENCIES_LOCK))
    return external


def main():
    sections = _platformio_sections()
    print("  %-10s %-13s %-6s %s" % ("target", "env", "hashed", "image inputs checked"))
    for target in sorted(version.TARGETS):
        env = version.TARGETS[target].get("platformio_env")
        if not env:
            continue  # the Flutter app has no image, only a stamp
        section = "env:%s" % env
        if section not in sections:
            failures.append("%s: %s is not in %s" % (target, section, _rel(PLATFORMIO_INI)))
            continue
        _check_declared_paths(target)
        if _env_option(section, "framework", sections) == "espidf":
            glob_dir, component = _cmake_component()
            _check_component(target, glob_dir, component)
            dependencies = _check_resolved_dependencies(target)
            detail = "%d component files (GLOB_RECURSE %s/*.*)%s" % (
                len(component), glob_dir,
                ", lock pinned for " + ", ".join(dependencies) if dependencies else "")
        else:
            detail = "declared roots/files exist only (build_src_filter selects directories)"
        print("  %-10s %-13s %-6d %s" % (target, env, len(_hashed(target)), detail))

    print()
    if failures:
        for line in failures:
            print("FAIL %s" % line)
        return 1
    print("PASS: every source file that reaches the ESP-IDF image is inside that target's hash, "
          "every ranged dependency is pinned by a hashed lock, and every declared root exists")
    return 0


if __name__ == "__main__":
    sys.exit(main())

from __future__ import annotations

import os
import plistlib
import re
import shutil
import subprocess
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[1]
PYTEST_COMMAND = "python3 -m pytest -p no:cacheprovider -n auto"
SUCCESS_MARKERS = {
    "scripts/check.sh": "✓ check 通过",
    "scripts/check-swift6.sh": "✓ Swift 6 typecheck 通过",
}


def write_executable(path: Path, body: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/bash\n" + body, encoding="utf-8")
    path.chmod(0o755)


def parse_calls(log_path: Path) -> list[list[str]]:
    if not log_path.exists():
        return []
    calls = []
    for line in log_path.read_text(encoding="utf-8").splitlines():
        fields = line.split("\t")
        assert fields[0] == "CALL"
        calls.append(fields[1:])
    return calls


def option_value(arguments: list[str], option: str) -> str:
    index = arguments.index(option)
    return arguments[index + 1]


def install_fake_toolchain(
    tmp_path: Path,
    allowed_sdks: list[Path],
    *,
    xcrun_sdk: Path | None = None,
    clt_sdks: list[Path] | None = None,
) -> dict[str, str]:
    fake_bin = tmp_path / "bin"
    tmpdir = tmp_path / "tmp"
    home = tmp_path / "home"
    for directory in (fake_bin, tmpdir, home):
        directory.mkdir(parents=True, exist_ok=True)

    allowed_file = tmp_path / "allowed-sdks.txt"
    allowed_file.write_text(
        "".join(f"{sdk}\n" for sdk in allowed_sdks),
        encoding="utf-8",
    )
    swiftc_log = tmp_path / "swiftc.log"
    xcrun_log = tmp_path / "xcrun.log"
    find_log = tmp_path / "find.log"
    forbidden_log = tmp_path / "forbidden.log"
    find_results = tmp_path / "find-results.txt"
    find_results.write_text(
        "".join(f"{sdk}\n" for sdk in (clt_sdks or [])),
        encoding="utf-8",
    )

    write_executable(
        fake_bin / "swiftc",
        r"""
set -u
if [[ -n "${FAKE_SWIFTC_LOG:-}" ]]; then
    {
        printf 'CALL'
        for argument in "$@"; do
            printf '\t%s' "$argument"
        done
        printf '\n'
    } >> "$FAKE_SWIFTC_LOG"
fi

sdk=""
output=""
has_target=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        -sdk)
            sdk="${2:-}"
            shift 2
            ;;
        -o)
            output="${2:-}"
            shift 2
            ;;
        -target)
            has_target=1
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done

compatible=0
if [[ -n "${FAKE_SWIFTC_ALLOWED:-}" && -f "$FAKE_SWIFTC_ALLOWED" ]]; then
    while IFS= read -r candidate; do
        if [[ -n "$candidate" && "$candidate" == "$sdk" ]]; then
            compatible=1
            break
        fi
    done < "$FAKE_SWIFTC_ALLOWED"
fi
if [[ "$compatible" -ne 1 ]]; then
    exit 1
fi

if [[ -n "$output" ]]; then
    mkdir -p "$(dirname "$output")"
    {
        printf '#!/bin/bash\n'
        printf 'echo fake-island-tests\n'
        printf 'exit %s\n' "${FAKE_TEST_BIN_EXIT:-0}"
    } > "$output"
    chmod 755 "$output"
    exit 0
fi

if [[ "$has_target" -eq 1 && "${FAKE_SWIFTC_FAIL_TARGET:-0}" == "1" ]]; then
    exit 1
fi
exit 0
""".lstrip(),
    )

    write_executable(
        fake_bin / "xcrun",
        r"""
if [[ -n "${FAKE_XCRUN_LOG:-}" ]]; then
    {
        printf 'CALL'
        for argument in "$@"; do
            printf '\t%s' "$argument"
        done
        printf '\n'
    } >> "$FAKE_XCRUN_LOG"
fi
if [[ "${1:-}" == "--sdk" && "${2:-}" == "macosx" && "${3:-}" == "--show-sdk-path" ]]; then
    if [[ -n "${FAKE_XCRUN_SDK:-}" ]]; then
        printf '%s\n' "$FAKE_XCRUN_SDK"
        exit 0
    fi
fi
exit 1
""".lstrip(),
    )

    write_executable(
        fake_bin / "find",
        r"""
if [[ -n "${FAKE_FIND_LOG:-}" ]]; then
    {
        printf 'CALL'
        for argument in "$@"; do
            printf '\t%s' "$argument"
        done
        printf '\n'
    } >> "$FAKE_FIND_LOG"
fi
if [[ -n "${FAKE_FIND_RESULTS:-}" && -f "$FAKE_FIND_RESULTS" ]]; then
    cat "$FAKE_FIND_RESULTS"
fi
exit 0
""".lstrip(),
    )

    write_executable(fake_bin / "perl", "exit 0\n")
    write_executable(fake_bin / "plutil", "exit 0\n")
    for tool in ("codesign", "ditto", "hdiutil", "open", "osascript"):
        write_executable(
            fake_bin / tool,
            r"""
if [[ -n "${FAKE_FORBIDDEN_LOG:-}" ]]; then
    printf '%s %s\n' "$(basename "$0")" "$*" >> "$FAKE_FORBIDDEN_LOG"
fi
exit 99
""".lstrip(),
        )

    return {
        "PATH": f"{fake_bin}:/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(home),
        "TMPDIR": str(tmpdir),
        "LC_ALL": "C",
        "FAKE_SWIFTC_ALLOWED": str(allowed_file),
        "FAKE_SWIFTC_LOG": str(swiftc_log),
        "FAKE_XCRUN_LOG": str(xcrun_log),
        "FAKE_XCRUN_SDK": str(xcrun_sdk) if xcrun_sdk else "",
        "FAKE_FIND_LOG": str(find_log),
        "FAKE_FIND_RESULTS": str(find_results),
        "FAKE_FORBIDDEN_LOG": str(forbidden_log),
    }


def make_script_project(tmp_path: Path) -> Path:
    project = tmp_path / "project"
    scripts = project / "scripts"
    scripts.mkdir(parents=True)
    for source in sorted((ROOT / "scripts").glob("*.sh")):
        shutil.copy2(source, scripts / source.name)

    (project / "build.sh").write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
    (project / "verify").write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
    resources = project / "Resources"
    resources.mkdir()
    (resources / "mediaremote-mini.pl").write_text("1;\n", encoding="utf-8")
    (resources / "Info.plist").write_text("<plist/>\n", encoding="utf-8")
    sources = project / "Sources"
    tests = sources / "Tests"
    tests.mkdir(parents=True)
    (sources / "App.swift").write_text("// fixture\n", encoding="utf-8")
    (sources / "IslandCore.swift").write_text("// fixture\n", encoding="utf-8")
    (tests / "IslandCoreTests.swift").write_text("// fixture\n", encoding="utf-8")
    return project


@pytest.mark.parametrize(
    "script",
    [
        ROOT / "build.sh",
        ROOT / "verify",
        *sorted((ROOT / "scripts").glob("*.sh")),
    ],
    ids=lambda path: str(path.relative_to(ROOT)),
)
def test_shell_scripts_parse_with_bash(script: Path) -> None:
    assert script.is_file()
    result = subprocess.run(
        ["/bin/bash", "-n", str(script)],
        cwd=ROOT,
        capture_output=True,
        text=True,
        timeout=10,
        check=False,
    )
    assert result.returncode == 0, result.stderr


def test_find_sdk_is_executable_and_prefers_compatible_sdkroot(tmp_path: Path) -> None:
    find_sdk = ROOT / "scripts" / "find_sdk.sh"
    assert os.access(find_sdk, os.X_OK)

    sdkroot = tmp_path / "SDKs" / "MacOSX-SDKROOT.sdk"
    xcrun_sdk = tmp_path / "SDKs" / "MacOSX-xcrun.sdk"
    sdkroot.mkdir(parents=True)
    xcrun_sdk.mkdir(parents=True)
    env = install_fake_toolchain(
        tmp_path,
        [sdkroot, xcrun_sdk],
        xcrun_sdk=xcrun_sdk,
    )
    env["SDKROOT"] = str(sdkroot)

    result = subprocess.run(
        [str(find_sdk)],
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=10,
        check=False,
    )

    assert result.returncode == 0, result.stderr
    assert result.stdout == f"{sdkroot}\n"
    calls = parse_calls(Path(env["FAKE_SWIFTC_LOG"]))
    assert len(calls) == 1
    assert calls[0][0:2] == ["-sdk", str(sdkroot)]
    assert calls[0][2] == "-typecheck"
    assert calls[0][3].endswith("/probe.swift")
    assert not Path(env["FAKE_XCRUN_LOG"]).exists()


def test_find_sdk_falls_back_through_xcrun_to_newest_clt_sdk(tmp_path: Path) -> None:
    env_sdk = tmp_path / "SDKs" / "MacOSX-env.sdk"
    xcrun_sdk = tmp_path / "SDKs" / "MacOSX-xcrun.sdk"
    clt_dir = tmp_path / "CLT"
    clt_12 = clt_dir / "MacOSX12.sdk"
    clt_99 = clt_dir / "MacOSX99.sdk"
    clt_100 = clt_dir / "MacOSX100.sdk"
    for sdk in (env_sdk, xcrun_sdk, clt_12, clt_99, clt_100):
        sdk.mkdir(parents=True)
    env = install_fake_toolchain(
        tmp_path,
        [clt_12],
        xcrun_sdk=xcrun_sdk,
        clt_sdks=[clt_12, clt_99, clt_100],
    )
    env["SDKROOT"] = str(env_sdk)

    result = subprocess.run(
        [str(ROOT / "scripts" / "find_sdk.sh")],
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=10,
        check=False,
    )

    assert result.returncode == 0, result.stderr
    assert result.stdout == f"{clt_12}\n"
    probe_order = [
        option_value(call, "-sdk")
        for call in parse_calls(Path(env["FAKE_SWIFTC_LOG"]))
    ]
    assert probe_order == [
        str(env_sdk),
        str(xcrun_sdk),
        str(clt_100),
        str(clt_99),
        str(clt_12),
    ]
    xcrun_calls = parse_calls(Path(env["FAKE_XCRUN_LOG"]))
    assert xcrun_calls == [["--sdk", "macosx", "--show-sdk-path"]]
    find_calls = parse_calls(Path(env["FAKE_FIND_LOG"]))
    assert find_calls == [
        [
            "/Library/Developer/CommandLineTools/SDKs",
            "-maxdepth",
            "1",
            "-name",
            "MacOSX*.sdk",
            "-print",
        ]
    ]
    tmpdir = Path(env["TMPDIR"])
    assert list(tmpdir.glob("mac-island-sdk.*")) == []


def test_find_sdk_fails_nonzero_without_compatible_candidate(tmp_path: Path) -> None:
    sdk = tmp_path / "SDKs" / "MacOSX-incompatible.sdk"
    sdk.mkdir(parents=True)
    env = install_fake_toolchain(tmp_path, [], xcrun_sdk=sdk)
    env["SDKROOT"] = str(sdk)

    result = subprocess.run(
        [str(ROOT / "scripts" / "find_sdk.sh")],
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=10,
        check=False,
    )

    assert result.returncode != 0
    assert result.stdout == ""
    assert "兼容的 macOS SDK" in result.stderr
    probe_order = [
        option_value(call, "-sdk")
        for call in parse_calls(Path(env["FAKE_SWIFTC_LOG"]))
    ]
    assert probe_order == [str(sdk), str(sdk)]


@pytest.mark.parametrize(
    ("script_name", "success_marker"),
    [
        ("scripts/check.sh", SUCCESS_MARKERS["scripts/check.sh"]),
        ("scripts/check-swift6.sh", SUCCESS_MARKERS["scripts/check-swift6.sh"]),
    ],
)
def test_check_scripts_report_sdk_and_success_exit_zero(
    tmp_path: Path,
    script_name: str,
    success_marker: str,
) -> None:
    project = make_script_project(tmp_path)
    sdk = tmp_path / "SDKs" / "MacOSX-test.sdk"
    sdk.mkdir(parents=True)
    env = install_fake_toolchain(tmp_path, [sdk], xcrun_sdk=sdk)
    env["SDKROOT"] = str(sdk)

    result = subprocess.run(
        ["/bin/bash", str(project / script_name)],
        cwd=project,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=10,
        check=False,
    )

    assert result.returncode == 0, result.stderr
    assert f"→ SDK: {sdk}" in result.stdout
    assert result.stdout.rstrip().endswith(success_marker)
    calls = parse_calls(Path(env["FAKE_SWIFTC_LOG"]))
    target_calls = [call for call in calls if "-target" in call]
    assert target_calls
    assert all(option_value(call, "-sdk") == str(sdk) for call in target_calls)
    if script_name == "scripts/check.sh":
        assert {option_value(call, "-target") for call in target_calls} == {
            "arm64-apple-macosx14.0",
            "x86_64-apple-macosx14.0",
        }
        compile_calls = [call for call in calls if "-o" in call]
        assert len(compile_calls) == 2
        assert all(option_value(call, "-sdk") == str(sdk) for call in compile_calls)
    else:
        assert len(target_calls) == 6


@pytest.mark.parametrize("script_name", sorted(SUCCESS_MARKERS))
def test_check_scripts_fail_without_sdk_and_do_not_claim_success(
    tmp_path: Path,
    script_name: str,
) -> None:
    project = make_script_project(tmp_path)
    env = install_fake_toolchain(tmp_path, [])

    result = subprocess.run(
        ["/bin/bash", str(project / script_name)],
        cwd=project,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=10,
        check=False,
    )

    assert result.returncode != 0
    assert SUCCESS_MARKERS[script_name] not in result.stdout
    assert "兼容的 macOS SDK" in result.stderr
    calls = parse_calls(Path(env["FAKE_SWIFTC_LOG"]))
    assert all("-target" not in call and "-o" not in call for call in calls)


def test_test_sh_uses_selected_sdk_and_preserves_test_exit_code(tmp_path: Path) -> None:
    project = make_script_project(tmp_path)
    sdk = tmp_path / "SDKs" / "MacOSX-test.sdk"
    sdk.mkdir(parents=True)
    env = install_fake_toolchain(tmp_path, [sdk], xcrun_sdk=sdk)
    env["SDKROOT"] = str(sdk)
    env["FAKE_TEST_BIN_EXIT"] = "7"

    result = subprocess.run(
        ["/bin/bash", str(project / "scripts" / "test.sh")],
        cwd=project,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=10,
        check=False,
    )

    assert result.returncode == 7
    compile_calls = [
        call
        for call in parse_calls(Path(env["FAKE_SWIFTC_LOG"]))
        if "-o" in call
    ]
    assert len(compile_calls) == 1
    assert option_value(compile_calls[0], "-sdk") == str(sdk)
    assert list(Path(env["TMPDIR"]).glob("island-tests.*")) == []


def test_check_sh_preserves_nested_failure_exit_code(tmp_path: Path) -> None:
    project = make_script_project(tmp_path)
    sdk = tmp_path / "SDKs" / "MacOSX-test.sdk"
    sdk.mkdir(parents=True)
    env = install_fake_toolchain(tmp_path, [sdk], xcrun_sdk=sdk)
    env["SDKROOT"] = str(sdk)
    env["FAKE_TEST_BIN_EXIT"] = "7"

    result = subprocess.run(
        ["/bin/bash", str(project / "scripts" / "check.sh")],
        cwd=project,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=10,
        check=False,
    )

    assert result.returncode == 7
    assert SUCCESS_MARKERS["scripts/check.sh"] not in result.stdout


def test_build_rejects_invalid_arch_before_toolchain_work(tmp_path: Path) -> None:
    env = install_fake_toolchain(tmp_path, [])
    env["ARCH"] = "ppc"
    env["APP_NAME"] = "Mac Island"

    result = subprocess.run(
        [str(ROOT / "build.sh")],
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=5,
        check=False,
    )

    assert result.returncode == 1
    assert "ARCH" in result.stderr and "ppc" in result.stderr
    assert parse_calls(Path(env["FAKE_SWIFTC_LOG"])) == []


def test_build_rejects_explicitly_empty_app_name_before_toolchain_work(
    tmp_path: Path,
) -> None:
    env = install_fake_toolchain(tmp_path, [])
    env["APP_NAME"] = ""

    result = subprocess.run(
        [str(ROOT / "build.sh")],
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=5,
        check=False,
    )

    assert result.returncode == 1
    assert "APP_NAME" in result.stderr
    assert parse_calls(Path(env["FAKE_SWIFTC_LOG"])) == []


def test_make_dmg_fails_fast_without_app(tmp_path: Path) -> None:
    missing_app = tmp_path / "missing" / "Mac Island.app"
    env = install_fake_toolchain(tmp_path, [])
    env["APP_PATH"] = str(missing_app)

    result = subprocess.run(
        ["/bin/bash", str(ROOT / "scripts" / "make_dmg.sh")],
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=10,
        check=False,
    )

    assert result.returncode == 1
    assert "找不到有效" in result.stderr
    assert str(missing_app) in result.stderr
    assert "✓ 安装镜像" not in result.stdout
    assert not Path(env["FAKE_FORBIDDEN_LOG"]).exists()


def test_make_dry_run_uses_unique_temp_and_atomic_checksum(tmp_path: Path) -> None:
    env = install_fake_toolchain(tmp_path, [])
    env.pop("SDKROOT", None)

    result = subprocess.run(
        ["/usr/bin/make", "-n", "dmg"],
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=10,
        check=False,
    )

    assert result.returncode == 0, result.stderr
    output = result.stdout
    assert "mktemp -d" in output
    assert ".MacIsland" not in output
    assert "CHECKSUM_TMP=" in output
    assert re.search(r"\bmv\b.*\bSHA256SUMS\b", output, flags=re.MULTILINE)
    assert not re.search(r">\s*\"?SHA256SUMS\"?", output, flags=re.MULTILINE)
    assert not Path(env["FAKE_FORBIDDEN_LOG"]).exists()


def test_gitignore_covers_python_test_artifacts() -> None:
    ignored_entries = {
        ".pytest_cache/",
        "__pycache__/",
        "*.pyc",
    }
    lines = {
        line.strip()
        for line in (ROOT / ".gitignore").read_text(encoding="utf-8").splitlines()
    }
    assert ignored_entries <= lines

    paths = [
        ".pytest_cache/example",
        "tests/__pycache__/test_scripts.cpython-313.pyc",
        "tests/example.pyc",
    ]
    result = subprocess.run(
        ["git", "check-ignore", "--no-index", "--stdin"],
        cwd=ROOT,
        input="".join(f"{path}\n" for path in paths),
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=10,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    assert set(result.stdout.splitlines()) == set(paths)


def test_contributing_documents_pytest_dependencies_and_bash_in_both_languages() -> None:
    content = (ROOT / "CONTRIBUTING.md").read_text(encoding="utf-8")
    assert content.count(PYTEST_COMMAND) == 2
    chinese, english = content.split("## English", 1)

    for section in (chinese, english):
        assert PYTEST_COMMAND in section
        assert "bash scripts/check.sh" in section
        assert "bash scripts/check-swift6.sh" in section
        assert "bash ./build.sh" in section
        assert "Bash" in section
        assert "Python 3" in section
        assert "pytest" in section
        assert "pytest-xdist" in section

    assert "测试期依赖" in chinese
    assert "test-only dependencies" in english


def test_documented_local_artifacts_match_bundle_version() -> None:
    info = plistlib.loads((ROOT / "Resources" / "Info.plist").read_bytes())
    version = info["CFBundleShortVersionString"]
    readme = (ROOT / "README.md").read_text(encoding="utf-8")
    for suffix in (
        "arm64.dmg",
        "x86_64.dmg",
        "arm64.zip",
        "x86_64.zip",
    ):
        assert f"dist/MacIsland-{version}-{suffix}" in readme

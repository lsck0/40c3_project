#!/usr/bin/env nu

# Run all automated test suites and report pass/fail summary.

def main [] {
    let suites = [
        "tests/test_latex.nu"
        "tests/test_faxmodem.nu"
        "tests/test_ocr_orientation.nu"
    ]

    mut failed = []
    for suite in $suites {
        print $"=== Running ($suite) ==="
        let res = (^nu $suite | complete)
        if ($res.stdout | str trim | is-not-empty) {
            print ($res.stdout | str trim)
        }
        if $res.exit_code != 0 {
            if ($res.stderr | str trim | is-not-empty) {
                print -e ($res.stderr | str trim)
            }
            print -e $"FAIL: ($suite) [exit=($res.exit_code)]"
            $failed = ($failed | append $suite)
        } else {
            print $"PASS: ($suite)"
        }
    }

    if ($failed | is-not-empty) {
        error make --unspanned { msg: $"failed test suites: ($failed | str join ', ')" }
    }
    print $"\nAll ($suites | length) test suites passed!"
}


#!/usr/bin/env nu

# Integration test helpers for end-to-end manual and CI verification.
#
# Subcommands:
#   ocr <tiff>          Run OCR + orientation fix + repair + sanitize on a TIFF
#   upside-down <tiff>  Flip a TIFF 180 deg and verify OCR recovers it
#   replay <tiff>       Synthesize a faxmodem JSON log for <tiff> and replay through `faxmodem.nu`
#   convert <tiff>      Run full `src/converter.nu` (requires pdflatex + prlimit on Linux)

use ../src/error.nu describe-error
use ../src/faxmodem.nu
use benchmark_ocr.nu [char-accuracy run-ocr-pipeline]
use fax_noise.nu simulate-fax-noise

def main [] {
    print "Usage: nu tests/integration.nu <ocr|upside-down|replay|convert> ..."
}

# Run OCR + orientation detection + LaTeX repair & sanitization on any fax TIFF.
def "main ocr" [
    input: path
    --level: float = 0.0  # Optional fax line noise level (0..1)
    --upside-down         # Flip 180 degrees before OCR
    --low-res             # Downsample to 204x98 DPI before OCR
] {
    let tmp = (mktemp --directory)
    try {
        let target = if $level > 0.0 or $upside_down or $low_res {
            let degraded = ($tmp | path join "degraded.tiff")
            simulate-fax-noise $input $degraded --level $level --upside-down=$upside_down --low-res=$low_res
            $degraded
        } else {
            $input
        }

        let res = (run-ocr-pipeline $target)
        print $"=== Rotated pages: ($res.rotated_pages) ==="
        print "=== Raw OCR ==="
        print ($res.ocr | str trim)
        print "=== Repaired & Sanitized LaTeX ==="
        print ($res.repaired | str trim)
        rm --recursive --force $tmp
    } catch { |err|
        rm --recursive --force $tmp
        error make --unspanned { msg: (describe-error $err) }
    }
}

# Flip a TIFF 180 degrees and compare OCR accuracy against the upright original.
def "main upside-down" [input: path = "test/inputA.tiff"] {
    let tmp = (mktemp --directory)
    try {
        let upright = (run-ocr-pipeline $input)
        let flipped = ($tmp | path join "flipped.tiff")
        simulate-fax-noise $input $flipped --level 0.0 --upside-down
        let recovered = (run-ocr-pipeline $flipped)
        let acc = (char-accuracy $upright.repaired $recovered.repaired)
        print {
            input: $input
            rotated_pages: $recovered.rotated_pages
            accuracy_pct: $acc
        }
        rm --recursive --force $tmp
    } catch { |err|
        rm --recursive --force $tmp
        error make --unspanned { msg: (describe-error $err) }
    }
}

# Replay a synthetic faxmodem JSON log stream for <input> through `faxmodem.nu`.
def "main replay" [
    input: path = "test/inputA.tiff"
    --from: string = "82393"
    --converter: path  # Custom converter script (defaults to mock converter that copies input)
] {
    let tmp = (mktemp --directory)
    try {
        let outbox = ($tmp | path join "outbox")
        let failed_dir = ($tmp | path join "failed-latex")
        let conv = if ($converter != null) {
            $converter | path expand
        } else {
            let mock = ($tmp | path join "mock_converter.nu")
            'def main [input: string, output: string] { open --raw $input | save --raw --force $output }' | save $mock
            $mock
        }

        let abs_input = ($input | path expand)
        let log_stream = [
            ({
                ts: "2026-12-29T12:00:00.000Z"
                level: "info"
                component: "sip"
                msg: ('inbound call 0 from "Integration Test" <sip:' + $from + '@voip.eventphone.de>, answering (tag=in-1 -> ' + $abs_input + ')')
            } | to json --raw)
            ({
                ts: "2026-12-29T12:00:15.000Z"
                level: "info"
                component: "receive"
                event: "fax received"
                msg: ('tag=in-1 file="' + $abs_input + '" result="OK" pages=1 bit_rate=9600 v34=no ecm=yes remote_id="' + $from + '" sip_status=200 duration_ms=15000')
            } | to json --raw)
        ] | str join "\n"

        $log_stream | faxmodem process-stream { |file, num|
            faxmodem convert-and-send $conv $file $num --outbox $outbox --failed-dir $failed_dir --send-fn { |target_num, tiff|
                print $"[integration] would enqueue ($tiff) -> ($target_num)"
            }
        } | ignore

        rm --recursive --force $tmp
    } catch { |err|
        rm --recursive --force $tmp
        error make --unspanned { msg: (describe-error $err) }
    }
}

# Run full `src/converter.nu` end-to-end into a temp directory (Linux with pdflatex + prlimit).
def "main convert" [
    input: path = "test/inputA.tiff"
    --output: path
    --failed-dir: path
] {
    let tmp = (mktemp --directory)
    let out = if ($output != null) { $output } else { $tmp | path join "reply.tif" }
    let fdir = if ($failed_dir != null) { $failed_dir } else { $tmp | path join "failed-latex" }
    let res = (^nu src/converter.nu $input $out --failed-dir $fdir | complete)
    print $"exit_code: ($res.exit_code)"
    if ($res.stderr | str trim | is-not-empty) {
        print "=== stderr ==="
        print ($res.stderr | str replace --all (char --integer 12) "\n---\n" | str trim)
    }
    if ($out | path type) == "file" {
        print $"reply written: ($out) [size=(ls $out | first | get size)]"
    }
    if ($fdir | path exists) {
        print $"archived failed faxes in ($fdir):"
        print (ls $fdir | get name)
    }
    if ($output == null) and ($failed_dir == null) {
        rm --recursive --force $tmp
    }
}


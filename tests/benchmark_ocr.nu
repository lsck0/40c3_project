#!/usr/bin/env nu

# OCR & LaTeX repair accuracy decay benchmark across simulated fax line noise levels.
#
# Runs the real OCR pipeline (tesseract -> gs aspect-ratio normalization ->
# orientation detection -> tesseract --psm 6 -> repair-latex -> sanitize-latex)
# across clean, noisy, low-res, and upside-down variants of an input fax TIFF
# and measures character accuracy against a ground-truth string (or the clean OCR).

use ../src/error.nu describe-error
use ../src/latex.nu [repair-latex sanitize-latex]
use ../src/ocr.nu normalize-page-orientation
use ../src/tiff.nu fax-resolution
use fax_noise.nu simulate-fax-noise

const OCR_DPI = 300

# Normalize whitespace for fair character-level accuracy comparison.
def normalize-text [text: string]: nothing -> string {
    $text | str replace --all (char --integer 12) " " | str replace --all --regex '\s+' ' ' | str trim
}

# Character accuracy in percent [0..100] based on Levenshtein edit distance.
export def char-accuracy [reference: string, candidate: string]: nothing -> float {
    let ref = (normalize-text $reference)
    let cand = (normalize-text $candidate)
    let max_len = ([($ref | str length) ($cand | str length)] | math max)
    if $max_len == 0 {
        return 100.0
    }
    let dist = ($ref | str distance $cand)
    let acc = ((1.0 - (($dist | into float) / ($max_len | into float))) * 100.0)
    ([0.0 $acc] | math max | math round --precision 1)
}

# Run the OCR + orientation normalization + LaTeX repair pipeline on a TIFF.
export def run-ocr-pipeline [input_tiff: path]: nothing -> record<ocr: string, repaired: string, rotated_pages: int> {
    let tmp = (mktemp --directory)
    try {
        open --raw $input_tiff | save --raw ($tmp | path join "input.tiff")
        let pdf_res = (do { cd $tmp; ^tesseract input.tiff fax pdf } | complete)
        if $pdf_res.exit_code != 0 {
            error make --unspanned { msg: $"tesseract pdf failed: ($pdf_res.stderr | str trim)" }
        }
        let pdf_path = ($tmp | path join "fax.pdf")
        let res_flag = (fax-resolution $pdf_path $OCR_DPI)
        let gs_res = (do {
            cd $tmp
            ^gs -q -dSAFER -dBATCH -dNOPAUSE -sDEVICE=pnggray -dDOINTERPOLATE $res_flag -sOutputFile=page-%04d.png fax.pdf
        } | complete)
        if $gs_res.exit_code != 0 {
            error make --unspanned { msg: $"gs failed: ($gs_res.stderr | str trim)" }
        }

        let pages = (glob ($tmp | path join "page-*.png") | sort)
        mut rotated_count = 0
        for p in ($pages | enumerate) {
            let orient = (normalize-page-orientation $pdf_path ($p.index + 1) $p.item $tmp $res_flag)
            if $orient.rotated {
                $rotated_count = $rotated_count + 1
            }
        }
        $pages | str join "\n" | save ($tmp | path join "pages.txt")
        let ocr_res = (do { cd $tmp; ^tesseract pages.txt snippet --psm 6 } | complete)
        if $ocr_res.exit_code != 0 {
            error make --unspanned { msg: $"tesseract ocr failed: ($ocr_res.stderr | str trim)" }
        }

        let ocr_text = (open --raw ($tmp | path join "snippet.txt") | decode utf-8)
        let repaired = ($ocr_text | repair-latex | sanitize-latex)
        rm --recursive --force $tmp
        { ocr: $ocr_text, repaired: $repaired.text, rotated_pages: $rotated_count }
    } catch { |err|
        rm --recursive --force $tmp
        error make --unspanned { msg: (describe-error $err) }
    }
}

# Benchmark OCR & repaired-LaTeX accuracy decay across noise levels.
def main [
    input: path = "test/inputA.tiff"  # Clean fax TIFF to degrade and benchmark
    --ground-truth: path              # Optional text/tex file with exact expected LaTeX
    --seed: int = 42                  # Seed for deterministic noise
    --json                            # Output results as JSON instead of table
] {
    let baseline = (run-ocr-pipeline $input)
    let reference = if ($ground_truth != null) {
        open --raw $ground_truth | decode utf-8
    } else {
        $baseline.repaired
    }

    let scenarios = [
        { name: "clean",        level: 0.0,  upside_down: false, low_res: false }
        { name: "upside-down",  level: 0.0,  upside_down: true,  low_res: false }
        { name: "low-res",      level: 0.0,  upside_down: false, low_res: true  }
        { name: "noise-0.1",    level: 0.1,  upside_down: false, low_res: false }
        { name: "noise-0.2",    level: 0.2,  upside_down: false, low_res: false }
        { name: "noise-0.35",   level: 0.35, upside_down: false, low_res: false }
        { name: "noise-0.5",    level: 0.5,  upside_down: false, low_res: false }
        { name: "noise-0.75",   level: 0.75, upside_down: false, low_res: false }
    ]

    let tmp = (mktemp --directory)
    let results = ($scenarios | each { |sc|
        let noisy_tiff = ($tmp | path join $"($sc.name).tiff")
        simulate-fax-noise $input $noisy_tiff --level $sc.level --upside-down=$sc.upside_down --low-res=$sc.low_res --seed $seed
        let run = (run-ocr-pipeline $noisy_tiff)
        {
            scenario: $sc.name
            level: $sc.level
            rotated: $run.rotated_pages
            ocr_acc_pct: (char-accuracy $reference $run.ocr)
            repaired_acc_pct: (char-accuracy $reference $run.repaired)
            chars_read: (normalize-text $run.repaired | str length)
        }
    })
    rm --recursive --force $tmp

    if $json {
        $results | to json
    } else {
        print $results
    }
}


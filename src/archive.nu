# Permanent archiving of faxes whose LaTeX compilation (or conversion) fails,
# preserving the original TIFF alongside OCR/LaTeX/error diagnostics for future tests.

export def archive-failed-fax [
    failed_dir: string
    input_tiff: string
    ocr_text: string
    repaired_tex: string
    error_text: string
]: nothing -> string {
    mkdir $failed_dir
    let ts = (date now | format date "%Y%m%dT%H%M%S%3fZ")
    let stem = ($input_tiff | path parse | get stem | str replace --all --regex '[^A-Za-z0-9._+-]' '_')
    let base = ($failed_dir | path join $"($ts)-($stem)")
    let archived_tiff = $"($base).tif"
    open --raw $input_tiff | save --raw --force $archived_tiff
    $ocr_text | save --force $"($base).ocr.txt"
    $repaired_tex | save --force $"($base).repaired.tex"
    $error_text | save --force $"($base).error.txt"
    $archived_tiff
}


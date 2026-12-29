# OCR orientation detection and Ghostscript 180-degree rotation helpers.
#
# Fax pages are occasionally fed into the sender's machine upside down (180 deg).
# Rather than relying solely on Tesseract OSD (which requires `osd.traineddata`
# and often fails on short LaTeX snippets with "Too few characters"), we score
# upright OCR confidence via Tesseract's TSV output and, if confidence is low,
# render a 180-degree rotated copy via Ghostscript and keep whichever orientation
# yields higher length-weighted OCR confidence.

const UPRIGHT_CONF_THRESHOLD = 75.0
const ROTATION_MIN_GAIN = 5.0

# Compute length-weighted mean word confidence (0..100) from Tesseract TSV output.
export def tsv-confidence [tsv_text: string]: nothing -> float {
    if ($tsv_text | str trim | is-empty) {
        return 0.0
    }

    let rows = (try { $tsv_text | from tsv } catch { [] })
    let words = (
        $rows
        | where { |r|
            let c = (try { $r.conf | into float } catch { -1.0 })
            let t = ($r.text? | default "" | into string | str trim)
            $c >= 0.0 and ($t | is-not-empty)
        }
    )

    if ($words | is-empty) {
        return 0.0
    }

    let totals = (
        $words
        | reduce --fold { weighted_sum: 0.0, weight: 0.0 } { |w, acc|
            let c = ($w.conf | into float)
            let len = ($w.text | into string | str trim | str length | into float)
            {
                weighted_sum: ($acc.weighted_sum + ($c * $len))
                weight: ($acc.weight + $len)
            }
        }
    )

    if $totals.weight <= 0.0 {
        0.0
    } else {
        $totals.weighted_sum / $totals.weight
    }
}

# Build the Ghostscript arguments to render a single page of `pdf_path` rotated 180 degrees.
export def gs-rotate180-args [
    pdf_path: string
    page_num: int
    res_flag: string
    output_png: string
]: nothing -> list<string> {
    [
        gs -q -dSAFER -dBATCH -dNOPAUSE -sDEVICE=pnggray -dDOINTERPOLATE
        $res_flag
        $"-dFirstPage=($page_num)" $"-dLastPage=($page_num)"
        $"-sOutputFile=($output_png)"
        -c "<</BeginPage {pop currentpagedevice /PageSize get aload pop translate 180 rotate}>> setpagedevice"
        -f $pdf_path
    ]
}

# Run a command either via a caller-provided sandbox/limit runner closure
# `|work_folder, log_path, cmd|` or directly if no runner is supplied.
def run-cmd [
    work_folder: string
    log_path: string
    cmd: list<string>
    runner?: closure
]: nothing -> nothing {
    if ($runner != null) {
        do $runner $work_folder $log_path $cmd
    } else {
        let bin = ($cmd | first)
        let args = ($cmd | skip 1)
        let res = (do { cd $work_folder; ^$bin ...$args } | complete)
        let out = ([$res.stdout, $res.stderr] | where { is-not-empty } | str join "\n")
        $out | save --force $log_path
        if $res.exit_code != 0 {
            error make --unspanned { msg: $"($bin) failed [exit=($res.exit_code)]: ($out | str trim)" }
        }
    }
}

# Detect if `page_png` (1-indexed `page_num` of `pdf_path`) is upside down.
# If rotating 180 degrees significantly improves Tesseract OCR confidence,
# overwrites `page_png` in place with the upright (180-deg rotated) image.
export def normalize-page-orientation [
    pdf_path: string
    page_num: int
    page_png: string
    work_folder: string
    res_flag: string
    --runner: closure
]: nothing -> record<rotated: bool, upright_conf: float, rotated_conf: float> {
    let up_base = $"orient-up-($page_num)"
    let up_tsv = $"($work_folder)/($up_base).tsv"
    run-cmd $work_folder $"($work_folder)/($up_base).log" [tesseract $page_png $up_base --psm 6 tsv] $runner
    let upright_conf = if ($up_tsv | path type) == "file" {
        open --raw $up_tsv | decode utf-8 | tsv-confidence $in
    } else {
        0.0
    }

    if $upright_conf >= $UPRIGHT_CONF_THRESHOLD {
        return { rotated: false, upright_conf: $upright_conf, rotated_conf: -1.0 }
    }

    let rot_png = $"($work_folder)/page-rot180-($page_num).png"
    let gs_cmd = (gs-rotate180-args $pdf_path $page_num $res_flag $rot_png)
    run-cmd $work_folder $"($work_folder)/orient-gs-($page_num).log" $gs_cmd $runner

    let rot_base = $"orient-rot-($page_num)"
    let rot_tsv = $"($work_folder)/($rot_base).tsv"
    run-cmd $work_folder $"($work_folder)/($rot_base).log" [tesseract $rot_png $rot_base --psm 6 tsv] $runner
    let rotated_conf = if ($rot_tsv | path type) == "file" {
        open --raw $rot_tsv | decode utf-8 | tsv-confidence $in
    } else {
        0.0
    }

    if $rotated_conf > ($upright_conf + $ROTATION_MIN_GAIN) {
        open --raw $rot_png | save --raw --force $page_png
        { rotated: true, upright_conf: $upright_conf, rotated_conf: $rotated_conf }
    } else {
        { rotated: false, upright_conf: $upright_conf, rotated_conf: $rotated_conf }
    }
}


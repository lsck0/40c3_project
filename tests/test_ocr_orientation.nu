#!/usr/bin/env nu

# Automated tests for upside-down OCR orientation detection, fax line noise
# accuracy decay, and permanent archiving of failed LaTeX compilations.

use std/assert
use ../src/archive.nu archive-failed-fax
use ../src/error.nu describe-error
use ../src/ocr.nu [tsv-confidence normalize-page-orientation]
use fax_noise.nu simulate-fax-noise
use benchmark_ocr.nu [char-accuracy run-ocr-pipeline]

def main [] {
    test-tsv-confidence
    test-upside-down-recovery
    test-low-res-recovery
    test-noise-accuracy-decay
    test-archive-failed-fax
    print "All OCR, orientation, noise, and archive tests passed!"
}

def test-tsv-confidence [] {
    assert equal (tsv-confidence "") 0.0
    let sample_tsv = [
        "level\tpage_num\tblock_num\tpar_num\tline_num\tword_num\tleft\ttop\twidth\theight\tconf\ttext"
        "5\t1\t1\t1\t1\t1\t0\t0\t10\t10\t90.0\thello"
        "5\t1\t1\t1\t1\t2\t10\t0\t10\t10\t80.0\tworld"
        "4\t1\t1\t1\t1\t0\t0\t0\t20\t10\t-1\t"
    ] | str join "\n"
    assert equal (tsv-confidence $sample_tsv) 85.0
}

def test-upside-down-recovery [] {
    let tmp = (mktemp --directory)
    try {
        let upright = (run-ocr-pipeline "test/inputA.tiff")
        assert equal $upright.rotated_pages 0

        let flipped = ($tmp | path join "upside_down.tiff")
        simulate-fax-noise "test/inputA.tiff" $flipped --level 0.0 --upside-down --seed 42

        let recovered = (run-ocr-pipeline $flipped)
        assert equal $recovered.rotated_pages 1

        let acc = (char-accuracy $upright.repaired $recovered.repaired)
        assert ($acc >= 95.0) $"expected >= 95% accuracy on upside-down fax, got ($acc)%"
        rm --recursive --force $tmp
    } catch { |err|
        rm --recursive --force $tmp
        error make --unspanned { msg: (describe-error $err) }
    }
}

def test-low-res-recovery [] {
    let tmp = (mktemp --directory)
    try {
        let upright = (run-ocr-pipeline "test/inputA.tiff")
        let lowres = ($tmp | path join "lowres.tiff")
        simulate-fax-noise "test/inputA.tiff" $lowres --level 0.0 --low-res --seed 42

        let recovered = (run-ocr-pipeline $lowres)
        let acc = (char-accuracy $upright.repaired $recovered.repaired)
        assert ($acc >= 85.0) $"expected >= 85% accuracy on low-res 204x98 fax, got ($acc)%"
        rm --recursive --force $tmp
    } catch { |err|
        rm --recursive --force $tmp
        error make --unspanned { msg: (describe-error $err) }
    }
}

def test-noise-accuracy-decay [] {
    let tmp = (mktemp --directory)
    try {
        let clean = (run-ocr-pipeline "test/inputA.tiff")

        let light_tiff = ($tmp | path join "light.tiff")
        let heavy_tiff = ($tmp | path join "heavy.tiff")
        simulate-fax-noise "test/inputA.tiff" $light_tiff --level 0.1 --seed 7
        simulate-fax-noise "test/inputA.tiff" $heavy_tiff --level 0.75 --seed 7

        let light_run = (run-ocr-pipeline $light_tiff)
        let heavy_run = (run-ocr-pipeline $heavy_tiff)

        let light_acc = (char-accuracy $clean.repaired $light_run.repaired)
        let heavy_acc = (char-accuracy $clean.repaired $heavy_run.repaired)

        assert ($light_acc >= 80.0) $"expected light noise accuracy >= 80%, got ($light_acc)%"
        assert ($light_acc >= $heavy_acc) $"expected light noise (($light_acc)%) >= heavy noise (($heavy_acc)%)"
        rm --recursive --force $tmp
    } catch { |err|
        rm --recursive --force $tmp
        error make --unspanned { msg: (describe-error $err) }
    }
}

def test-archive-failed-fax [] {
    let tmp = (mktemp --directory)
    try {
        let failed_dir = ($tmp | path join "failed-latex")
        let archived = (archive-failed-fax $failed_dir "test/inputA.tiff" "raw ocr" '\broken{tex}' "pdflatex failed")

        assert equal ($archived | path type) "file"
        let base = ($archived | str replace --regex '\.tif$' '')
        assert equal (open --raw $archived) (open --raw "test/inputA.tiff")
        assert equal (open --raw $"($base).ocr.txt" | decode utf-8) "raw ocr"
        assert equal (open --raw $"($base).repaired.tex" | decode utf-8) '\broken{tex}'
        assert equal (open --raw $"($base).error.txt" | decode utf-8) "pdflatex failed"

        rm --recursive --force $tmp
    } catch { |err|
        rm --recursive --force $tmp
        error make --unspanned { msg: (describe-error $err) }
    }
}

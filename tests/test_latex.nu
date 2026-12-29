#!/usr/bin/env nu

# Automated unit tests for OCR LaTeX repair and security allowlist sanitization.

use std/assert
use ../src/latex.nu [repair-latex sanitize-latex]

def main [] {
    test-repair-environments
    test-repair-commands
    test-repair-math-and-dollars
    test-sanitize-blocks-dangerous-commands
    test-sanitize-keeps-valid-latex
    print "All latex tests passed!"
}

def test-repair-environments [] {
    # Misread environment name `\end{equatton}` should match open `\begin{equation}`
    let input = "Stokes' theorem: \\begin{equation}\n\\int_M d\\omega = \\int_{\\partial M} \\omega\n\\end{equatton}"
    let fixed = ($input | repair-latex)
    assert ($fixed | str contains '\begin{equation}')
    assert ($fixed | str contains '\end{equation}')

    # Real fax OCR where `{` was misread as `i` and `}` as `y` (`\beginiequat tony`)
    let real_ocr = "Stokes‘ theorem:\n\n\\beginiequat tony\n\n\\int_M d\\omega = \\int_{\\partial M} \\omega\n\\end{equation}"
    let real_fixed = ($real_ocr | repair-latex | sanitize-latex)
    assert equal $real_fixed.removed []
    assert ($real_fixed.text | str contains "Stokes' theorem:")
    assert ($real_fixed.text | str contains '\begin{equation}')
    assert ($real_fixed.text | str contains '\end{equation}')

    # Real fax OCR with misread `{` AND trailing speckle (`\beginiequation}+`)
    let speckle_ocr = "Stokes' theorem:\n\n\\beginiequation}+\n\n\\int_M d\\omega = \\int_{\\partial M} \\omega\n\\end{equation}"
    let speckle_fixed = ($speckle_ocr | repair-latex | sanitize-latex)
    assert equal $speckle_fixed.removed []
    assert ($speckle_fixed.text | str contains '\begin{equation}')
    assert not ($speckle_fixed.text | str contains '}+')
}

def test-repair-commands [] {
    # Close typo in known command (`\frax` -> `\frac`, `\alhpa` -> `\alpha`? Wait: distance 1 `\frqc` -> `\frac`, `\intt` -> `\int`)
    let fixed = ('\frac{1}{2} + \alpa' | repair-latex)
    assert ($fixed | str contains '\frac{1}{2}')
    assert ($fixed | str contains '\alpha')
}

def test-repair-math-and-dollars [] {
    # Section sign misread for `$`, quote misread for `^`
    let fixed = ('§x"2 + y"2 = 1§' | repair-latex)
    assert ($fixed | str contains '$x^2 + y^2 = 1$')
}

def test-sanitize-blocks-dangerous-commands [] {
    let malicious = '\input{/etc/passwd} \write18{id} \directlua{os.execute("id")} \catcode`\@=11 \csname foo\endcsname ^^5cinput{a} \unknowncmd{x}'
    let res = ($malicious | sanitize-latex)

    assert not ($res.text | str contains '\input')
    assert not ($res.text | str contains '\write')
    assert not ($res.text | str contains '\directlua')
    assert not ($res.text | str contains '\catcode')
    assert not ($res.text | str contains '\csname')
    assert not ($res.text | str contains '^^5c')
    assert ($res.text | str contains '\faxunknowncmd')
    assert (($res.removed | length) >= 5)
}

def test-sanitize-keeps-valid-latex [] {
    let valid = '\begin{align*} \int_0^\infty e^{-x^2} \, dx &= \frac{\sqrt{\pi}}{2} \end{align*}'
    let res = ($valid | sanitize-latex)
    assert equal $res.removed []
    assert ($res.text | str contains '\begin{align*}')
    assert ($res.text | str contains '\frac{\sqrt{\pi}}{2}')
    assert ($res.text | str contains '\end{align*}')
}


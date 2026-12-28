let MARKER = ">>>MARKER<<<"
let ERROR_LINE_COUNT_MAX = 50
let WRAPPER_SNIPPET = r#'\documentclass[11pt, a4paper]{article}
\usepackage[T1]{fontenc}
\usepackage[english]{babel}
\usepackage[left=2.5cm, right=2.5cm, top=3cm, bottom=3cm]{geometry}
\usepackage[tracking=true]{microtype}
\usepackage{aliascnt}
\usepackage{amsmath}
\usepackage{amssymb}
\usepackage{amsthm}
\usepackage{array}
\usepackage{booktabs}
\usepackage{caption}
\usepackage{centernot}
\usepackage{enumerate}
\usepackage{epigraph}
\usepackage{etoolbox}
\usepackage{faktor}
\usepackage{float}
\usepackage{fontspec}
\usepackage{fvextra}
\usepackage{lmodern}
\usepackage{mathtools}
\usepackage{ragged2e}
\usepackage{siunitx}
\usepackage{verbatim}
\usepackage{wrapfig}
\usepackage{xcolor}
\usepackage{xparse}
\usepackage{xurl}
\usepackage{csquotes}

\setmainfont{TeX Gyre Pagella}[Scale=1.0]

\begin{document}

>>>MARKER<<<

\end{document}
'#

let WRAPPER_ERROR = r#'\documentclass[11pt, a4paper]{article}
\usepackage[left=2.5cm, right=2.5cm, top=3cm, bottom=3cm]{geometry}
\usepackage{fontspec}
\usepackage{fvextra}

\begin{document}

\begin{Verbatim}[breaklines, breakanywhere, fontsize=\small]
>>>MARKER<<<
\end{Verbatim}

\end{document}
'#

def tex_snippet_to_tiff [file_path: string]: nothing -> string {
  let input_path = realpath $file_path;
  let output_folder = dirname (realpath $file_path);
  let latex_path = $output_folder ++ "/main.tex";
  let pdf_path = $output_folder  ++ "/main.pdf";
  let tiff_path = $output_folder ++ "/main.tiff";
  let snippet = open $input_path;

  $WRAPPER_SNIPPET | str replace $MARKER $snippet | save --force $latex_path;
  let result = do { ^lualatex --interaction=nonstopmode --output-directory $output_folder $latex_path } | complete;
  if $result.exit_code != 0 {
    let log_tail = $result.stdout | lines | last $ERROR_LINE_COUNT_MAX | str join "\n";
    $WRAPPER_ERROR | str replace $MARKER $log_tail | save --force $latex_path;
    lualatex --interaction=nonstopmode --output-directory $output_folder $latex_path;
  }

  magick $pdf_path -background white -alpha remove -threshold 50% -type bilevel -depth 1 $tiff_path;

  return $tiff_path;
}

def test_tex_snippet_to_tiff []: nothing -> nothing {
  print (tex_snippet_to_tiff ($env.FILE_PWD + "/../tests/tex/a/good_snippet.tex"));
  print (tex_snippet_to_tiff ($env.FILE_PWD + "/../tests/tex/b/bad_snippet.tex"));
}

def main [
  --test
]: nothing -> nothing {
  if (not $test) {return;}

  test_tex_snippet_to_tiff;
}

const FAX_WIDTH_IN = 8.47 # every fax page is 215 mm wide

# Ghostscript resolution flag for a PDF that tesseract made from a fax TIFF.
# tesseract uses the vertical resolution for both axes, which stretches low resolution faxes to
# twice their width. This scales every page back to the real width of a fax.
export def fax-resolution [pdf_path: string, dpi: int]: nothing -> string {
  let width_pt = open --raw $pdf_path
    | into binary
    | decode iso-8859-1
    | parse --regex '/MediaBox \[0 0 (?<width>[\d.]+)'
    | first
    | get width
    | into float;
  return $"-r($FAX_WIDTH_IN * 72 * $dpi / $width_pt)x($dpi)";
}

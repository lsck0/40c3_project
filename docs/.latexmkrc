use Digest::MD5 qw(md5_hex);
use File::Copy;
use Fcntl qw(:flock);
use File::Basename;
use File::Find;
use File::Path qw(make_path);
use IO::Handle;
use List::Util qw(max min sum);

$pdf_mode = 1;
$pdflatex = 'internal header_pdflatex %O %S';
# the ornaments draw only under lualatex with shell escape; a -pvc draft and NOTES_ORNAMENTS=0 keep pdflatex, NOTES_ORNAMENTS=1 grows them anyway
my $continuous = grep { /^--?pvc$/ } @ARGV;
my $ornaments  = ($ENV{NOTES_ORNAMENTS} // ($continuous ? '0' : '1')) ne '0';
$cleanup_includes_cusdep_generated = 1;
# a cold build or renamed chapters need passes for the stamped ids, the glossary and the labels on top of latexmk's 5
$max_repeat = 10;
$clean_ext .= ' pdflatex-big.fmt pdflatex-big.log pdflatex-big.stamp %R-preamble.fmt %R-preamble.hash %R-preamble.inputs'
    . ' %R-preamble.lock %R-preamble.log %R.includeonly %R.partial synctex.gz alg glg glo gls ist ptc';

my @default_options = ('-synctex=1', '-interaction=nonstopmode', '-file-line-error');
my $header_file     = 'header.sty';

# a format is found by name through TEXFORMATS, as pdftex names its recorder file after a format given with a directory
my $build_directory = 'build';
$out_dir = $aux_dir = $build_directory;
make_path($build_directory);
$ENV{TEXINPUTS}  = ".:$build_directory:" . ($ENV{TEXINPUTS} // '');
$ENV{TEXFORMATS} = "$build_directory:" . ($ENV{TEXFORMATS} // '');

sub build_path {
    my ($name) = @_;
    die "latexmkrc: no name of a build file\n" unless length $name;
    die "latexmkrc: $name is absolute\n" if $name =~ m{^/};
    return "$build_directory/$name";
}

# the notes keep their tool files in config/ and their pdf under build/, a project keeps both beside its source
my $config_directory = -d 'config' ? 'config' : '.';

sub file_read {
    my ($file) = @_;
    die "latexmkrc: no file to read\n" unless defined $file;
    die "latexmkrc: $file is a directory\n" if -d $file;
    return -e $file ? do { local (@ARGV, $/) = $file; <> } // '' : '';
}

sub file_write {
    my ($file, $content) = @_;
    die "latexmkrc: nothing to write to $file\n" unless defined $content;
    open(my $out, '>', $file) or die "cannot write $file: $!\n";
    print $out $content;
    close($out) or die "cannot write $file: $!\n";
}

# a tex file without its comments
sub tex_read { return file_read($_[0]) =~ s/(?<!\\)%.*$//mgr }

# a rename never leaves the file half written for an editor or a concurrent reader
sub file_replace {
    my ($file, $content) = @_;
    die "latexmkrc: nothing to replace $file by\n" unless defined $content;
    my $temp = "$file.$$";
    file_write($temp, $content);
    die "latexmkrc: $temp was not written whole\n" unless -s $temp || $content eq '';
    chmod((stat $file)[2] & 07777, $temp) if -e $file;
    rename($temp, $file) or die "cannot replace $file: $!\n";
}

# held until the returned handle closes
sub lock_wait {
    my ($file) = @_;
    open(my $lock, '>>', $file) or die "cannot write $file: $!\n";
    flock($lock, LOCK_EX) or die "cannot lock $file: $!\n";
    return $lock;
}

# ---- build lock -------------------------------------------------------------

# one lock per document: an editor's -pvc on one leaves the others free
our %build_locks;
our @build_jobs;

sub build_lock_take {
    my ($job) = @_;
    die "latexmkrc: a lock needs a document's name\n" unless length $job;
    die "latexmkrc: $job is locked twice\n" if $build_locks{$job};
    my $file = build_path("$job.lock");
    open(my $lock, '+>>', $file) or die "cannot write $file: $!\n";
    unless (flock($lock, LOCK_EX | LOCK_NB)) {
        seek($lock, 0, 0);
        my $holder = <$lock> // '';
        chomp $holder;
        print STDERR "latexmkrc: another build holds $file" . ($holder ne '' ? " ($holder)" : '') . ", $job.tex left to it\n";
        return 0;
    }
    truncate($lock, 0);
    $lock->autoflush(1);
    print $lock "latexmk pid $$\n";
    $build_locks{$job} = $lock;
    return 1;
}

{
    # latexmk reads the rc before its arguments, so held documents can still be dropped from them
    my %job_of = map { $_ => (/^(.+?)(?:\.tex)?$/)[0] } grep { !/^-/ && !/\s/ && (/\.tex$/ ? -f : -f "$_.tex") } @ARGV;
    my %jobs   = map { $_ => 1 } values %job_of;
    # the notes' scripts take the lock themselves and say so in NOTES_BUILD_LOCKED
    my $lock_wanted = ($ENV{NOTES_BUILD_LOCKED} // '') ne '1';
    if (%jobs) {
        @build_jobs = grep { !$lock_wanted || build_lock_take($_) } sort keys %jobs;
        exit 1 unless @build_jobs;
        my %free = map { $_ => 1 } @build_jobs;
        @ARGV = grep { !exists $job_of{$_} || $free{$job_of{$_}} } @ARGV;
    } else {
        @default_files = grep { !$lock_wanted || build_lock_take(basename($_, '.tex')) } sort glob('*.tex');
        exit 1 unless @default_files;
        @build_jobs = map { basename($_, '.tex') } @default_files;
    }
}

# ---- header options ---------------------------------------------------------

sub preamble_read { return (split /^.*\\begin\{document\}/m, file_read($_[0]), 2)[0] // '' }

sub header_options {
    my ($preamble) = @_;
    die "latexmkrc: no preamble to read options from\n" unless defined $preamble;
    (my $code = $preamble) =~ s/(?<!\\)%.*$//mg;
    return () unless $code =~ /\\usepackage\s*\[([^\]]*)\]\s*\{header\}/;
    return map { s/^\s+|\s+$//gr } split /,/, $1;
}

my $header_lualatex = $ornaments && grep { $_ eq 'florilegium' } header_options(preamble_read('main.tex'));

# ---- id stamping ------------------------------------------------------------

my $ledger_file = "$config_directory/ids.ledger";
my $id_digits   = 5;
my $id_space    = 16**$id_digits;
my $id_format   = "%0${id_digits}X";
my $id_pattern  = qr/[0-9A-F]{$id_digits}/;
# NOTES_CHECK=1 writes no source: a build that would stamp an id or add a ledger entry fails instead
my $ids_check   = ($ENV{NOTES_CHECK} // '') eq '1';

# the notes' scripts/lint.nu reads this line to find the same environments, so it stays one single-quoted string on one line
my $theorem_command_pattern = '\\\\(?:newtheorem\*?|header@sharedtheorem|header@quotable)\{([^}#]+)\}';

sub theorem_envs {
    my %envs = map { $_ => 1 } map { /$theorem_command_pattern/g } grep { !/^\s*%/ } split /\n/, file_read($header_file);
    die "latexmkrc: no \\newtheorem found in $header_file\n" unless %envs;
    die "latexmkrc: an environment's name holds a space\n" if grep { /\s/ } keys %envs;
    return keys %envs;
}

# only what the document reaches, so build copies and commented out chapters keep their notes unstamped
sub tex_files {
    my ($source) = @_;
    die "latexmkrc: no source to walk\n" unless length $source;
    my @queue = ($source);
    my (%seen, @files);
    while (defined(my $file = shift @queue)) {
        $file =~ s/^\s+|\s+$//g;
        $file =~ s/^(\.\/)+//;
        $file .= '.tex' unless $file =~ /\.tex$/;
        next if $seen{$file}++ || !-f $file;
        push @files, "./$file";
        my $code = tex_read($file);
        push @queue, $1 while $code =~ /\\(?:input|include|loadglsentries)\s*(?:\[[^\]]*\])?\s*\{([^}]+)\}/g;
    }
    die "latexmkrc: $source is missing\n" unless @files;
    return sort @files;
}

sub env_begins {
    my ($code, $env_pattern) = @_;
    die "latexmkrc: no environments to look for\n" unless length $env_pattern;
    my @found;
    while ($code =~ /\\begin\{($env_pattern)\}/g) {
        my %begin = (env => $1, after => pos($code));
        my $p = $begin{after};
        $p++ while $p < length($code) && substr($code, $p, 1) =~ /[ \t]/;
        if ($p < length($code) && substr($code, $p, 1) eq '[') {
            my $depth = 0;
            for (my $q = $p + 1; $q < length($code); $q++) {
                my $c = substr($code, $q, 1);
                if ($c eq '\\') { $q++; next }
                $depth++ if $c eq '{';
                $depth-- if $c eq '}';
                if ($c eq ']' && $depth == 0) {
                    $begin{close} = $q;
                    $begin{note}  = substr($code, $p + 1, $q - $p - 1);
                    last;
                }
            }
            $begin{unterminated} = !defined $begin{close};
        }
        push @found, \%begin;
    }
    return @found;
}

sub note_id {
    my ($note) = @_;
    return undef unless defined $note;
    return $1 if $note =~ /^\s*($id_pattern)\s*$/ || $note =~ /\|\s*($id_pattern)\s*$/;
    return undef;
}

sub ids_stamp {
    my ($source) = @_;
    my $env_pattern = join '|', map { quotemeta } sort { length $b <=> length $a } theorem_envs();
    my $lock = lock_wait($ledger_file);
    my %issued = map { $_ => 1 } file_read($ledger_file) =~ /^($id_pattern)\s/mg;
    die "latexmkrc: $ledger_file holds no id\n" if -s $ledger_file && !%issued;

    my (%content, %original, %seen_at);
    for my $file (tex_files($source)) {
        $original{$file} = file_read($file);
        my @lines = split /^/m, $original{$file};
        $content{$file} = \@lines;
        for my $i (0 .. $#lines) {
            my ($code) = split /(?<!\\)%/, $lines[$i], 2;
            for my $begin (env_begins($code, $env_pattern)) {
                my $id = note_id($begin->{note}) // next;
                my $where = "$file:" . ($i + 1);
                die "latexmkrc: id $id used twice, $seen_at{$id} and $where\n" if $seen_at{$id};
                $seen_at{$id} = $where;
            }
        }
    }

    my (@new_entries, @unstampable);
    for my $id (sort keys %seen_at) {
        push @new_entries, "$id adopted $seen_at{$id}" unless $issued{$id};
        $issued{$id} = 1;
    }

    for my $file (sort keys %content) {
        my $lines = $content{$file};
        my $changed = 0;
        die "latexmkrc: $file was read as nothing\n" unless @$lines || $original{$file} eq '';
        for my $i (0 .. $#$lines) {
            my ($code, $comment) = split /(?<!\\)%/, $lines->[$i], 2;
            my $where = "$file:" . ($i + 1);
            my $stamped = 0;
            # right to left, so the offsets of earlier begins hold
            for my $begin (reverse env_begins($code, $env_pattern)) {
                next if defined note_id($begin->{note});
                if ($begin->{unterminated}) {
                    push @unstampable, "$where: [note] of $begin->{env} spans lines, put it on one line";
                    next;
                }
                # odd $ count: an unbraced ] inside math ended the note, as in LaTeX
                if (defined $begin->{note} && (() = $begin->{note} =~ /(?<!\\)\$/g) % 2) {
                    push @unstampable, "$where: [note] of $begin->{env} ends inside math, brace the ]";
                    next;
                }
                my $id;
                do { $id = sprintf($id_format, int(rand($id_space))) } while $issued{$id};
                $issued{$id} = 1;
                push @new_entries, "$id $begin->{env} $where";
                if (defined $begin->{close}) { substr($code, $begin->{close}, 0) = "|$id" }
                else                         { substr($code, $begin->{after}, 0) = "[$id]" }
                $stamped = 1;
            }
            next unless $stamped;
            $lines->[$i] = defined $comment ? "$code%$comment" : $code;
            $changed = 1;
        }
        next if !$changed || $ids_check;
        die "latexmkrc: stamping $file lost text\n" unless length(join '', @$lines) > length $original{$file};
        if (file_read($file) ne $original{$file}) {
            print "latexmkrc: $file changed while stamping, stamped on the next pass\n";
            @new_entries = grep { !/ \Q$file\E:\d+$/ } @new_entries;
            next;
        }
        file_replace($file, join '', @$lines);
        print "latexmkrc: stamped ids into $file\n";
    }

    if ($ids_check) {
        close($lock);
        die "latexmkrc: NOTES_CHECK: unstamped or unledgered ids, stamp them on the desktop and commit\n"
            . join('', map { "  $_\n" } @new_entries, @unstampable)
            if @new_entries || @unstampable;
        return;
    }
    print $lock "$_\n" for @new_entries;
    close($lock);
    # after the others are stamped and ledgered, so one bad head costs no other note its id
    die "latexmkrc: notes that cannot be stamped:\n" . join('', map { "  $_\n" } @unstampable) if @unstampable;
}

# ---- precompiled preamble ---------------------------------------------------

my $preamble_failed_suffix = ' failed';
my $installation_id;

# the book needs more than the 5000000 words of memory pdflatex.fmt fixes, and a format's memory is set when it is dumped
my $base_format = 'pdflatex-big';
my $base_memory = 12000000;
# pdftex dumps at most 12000000 words; extra_mem_top (tokens), extra_mem_bot (boxes) and the pool are read at each run instead
my %base_sizes  = (
    main_memory   => $base_memory,
    extra_mem_top => 30000000,
    extra_mem_bot => 30000000,
    pool_size     => 20000000,
    max_strings   => 1000000,
    save_size     => 1000000,
);
$ENV{$_} //= $base_sizes{$_} for qw(extra_mem_top extra_mem_bot pool_size max_strings save_size);

# dumped under another name and renamed, as a running pdflatex or the html build may be reading the old one
sub format_dump {
    my ($name, @arguments) = @_;
    die "latexmkrc: a format needs a name\n" unless length $name;
    die "latexmkrc: nothing to dump into $name\n" unless @arguments;
    my $format = build_path($name);
    unlink "$format-dump.fmt";
    my $failed = system('pdflatex', '-ini', '-interaction=nonstopmode', "-output-directory=$build_directory",
                        "-jobname=$name-dump", @arguments) != 0 || !-e "$format-dump.fmt";
    rename("$format-dump.log", "$format.log");
    if ($failed) { unlink "$format-dump.fmt" }
    else         { rename("$format-dump.fmt", "$format.fmt") or die "cannot replace $format.fmt: $!\n" }
    die "latexmkrc: $format.fmt is empty\n" unless $failed || -s "$format.fmt";
    return !$failed;
}

sub base_format {
    my $base       = build_path($base_format);
    my $stamp_file = "$base.stamp";
    my $lock       = lock_wait("$base.lock");
    my $stamp_now  = installation_id();
    die "latexmkrc: the installation has no id\n" unless length $stamp_now;
    return $base if $stamp_now eq file_read($stamp_file) && -e "$base.fmt";
    print "latexmkrc: dumping $base.fmt with $base_memory words of main memory\n";
    local @ENV{keys %base_sizes} = values %base_sizes;
    unless (format_dump($base_format, '-etex', '-translate-file=cp227.tcx', '*pdflatex.ini')) {
        print "latexmkrc: dumping $base.fmt failed, see $base.log; using pdflatex.fmt\n";
        return 'pdflatex';
    }
    file_write($stamp_file, $stamp_now);
    return $base;
}

sub installation_id {
    return $installation_id if defined $installation_id;
    my $version     = `pdflatex --version` // '';
    chomp(my $installed = `kpsewhich -engine=pdftex pdflatex.fmt` // '');
    my $mtime       = $installed ne '' ? (stat $installed)[9] // '' : '';
    die "latexmkrc: pdflatex is not on PATH\n" unless length $version;
    $installation_id = ((split /\n/, $version)[0] // '') . " $mtime " . join(' ', map { "$_=$base_sizes{$_}" } sort keys %base_sizes);
    return $installation_id;
}

# what the last format dump read from the project, as -pvc must watch it too; before any dump, the local packages
sub preamble_inputs {
    my ($fmt_name) = @_;
    die "latexmkrc: no format to read inputs of\n" unless length $fmt_name;
    return -e "$fmt_name.inputs" ? split /\n/, file_read("$fmt_name.inputs") : sort glob('*.sty');
}

sub preamble_hash {
    my ($preamble, $fmt_name) = @_;
    die "latexmkrc: no preamble to hash\n" unless defined $preamble;
    my @inputs = preamble_inputs($fmt_name);
    my $md5 = Digest::MD5->new;
    $md5->add($preamble, installation_id(), join("\n", @inputs));
    for my $input (@inputs) {
        $md5->add("\n$input\n");
        if (open(my $fh, '<', $input)) { $md5->addfile($fh); close($fh) }
        else                           { $md5->add('missing') }
    }
    return $md5->hexdigest;
}

# of the files the dump read, the local ones hold the preamble's state; absolute ones are the tex installation's
sub preamble_inputs_record {
    my ($source, $fmt_name) = @_;
    die "latexmkrc: $source is missing\n" unless -e $source;
    my $recorded = "$fmt_name-dump.fls";
    return unless -e $recorded;
    my $main = $source =~ s/^(\.\/)+//r;
    my %inputs;
    for my $input (map { s/^(\.\/)+//r } file_read($recorded) =~ /^INPUT (.+)$/mg) {
        # a format as an input would make latexmk rerun the whole book after every dump, and installation_id holds its state
        next if $input =~ m{^/} || $input =~ m{^\Q$build_directory\E/} || $input eq $main || $input =~ /\.fmt$/
             || !-f $input;
        $inputs{$input} = 1;
    }
    die "latexmkrc: $recorded records no input\n" unless file_read($recorded) =~ /^INPUT /m;
    unlink $recorded;
    file_write("$fmt_name.inputs", join '', map { "$_\n" } sort keys %inputs);
}

sub preamble_format {
    my ($source, $preamble, @options) = @_;
    die "latexmkrc: $source is missing\n" unless -e $source;
    die "latexmkrc: $source has no preamble\n" unless length $preamble;
    my $fmt_job   = basename($source, '.tex') . '-preamble';
    my $fmt_name  = build_path($fmt_job);
    my $hash_file = "$fmt_name.hash";
    # a -pvc run and a one-off build in the same directory would otherwise dump over each other
    my $lock      = lock_wait("$fmt_name.lock");
    my $hash_now  = preamble_hash($preamble, $fmt_name);
    my $hash_old  = file_read($hash_file);

    # the html build runs on the base format directly, so it has to exist whenever the preamble format does
    return $fmt_name if $hash_now eq $hash_old && -e "$fmt_name.fmt" && -e build_path("$base_format.fmt");
    # a broken preamble costs one dump attempt, not one per pass
    return undef if $hash_old eq $hash_now . $preamble_failed_suffix;

    unless (`kpsewhich mylatexformat.ltx`) {
        print "latexmkrc: mylatexformat.ltx not installed, compiling without a precompiled preamble\n";
        return undef;
    }
    print "latexmkrc: preamble changed, rebuilding $fmt_name.fmt\n";
    my @shell_escape = grep { /^-(no-)?shell-escape$/ } @options;
    my $dumped = format_dump($fmt_job, '-recorder', @shell_escape, '&' . basename(base_format()), 'mylatexformat.ltx', $source);
    preamble_inputs_record($source, $fmt_name);
    $hash_now = preamble_hash($preamble, $fmt_name);
    file_write($hash_file, $hash_now . ($dumped ? '' : $preamble_failed_suffix));
    return $fmt_name if $dumped;
    unlink "$fmt_name.fmt";
    print "latexmkrc: format dump failed, see $fmt_name.log; compiling without it\n";
    return undef;
}

# ---- partial builds ---------------------------------------------------------

# header.sty reads the chapters from build/<job>.includeonly; a partial run leaves the last full run's index and glossary in place
my $includeonly_suffix = '.includeonly';
my $partial_suffix     = '.partial';
my $includeonly_all    = "% every chapter\n";
my $partial_off        = ($ENV{NOTES_PARTIAL} // '') eq '0';
my $partial_active     = 0;

# whether the choice changed
sub includeonly_write {
    my ($root, @only) = @_;
    die "latexmkrc: no document to choose chapters of\n" unless length $root;
    die "latexmkrc: a chapter's path holds a comma or brace\n" if grep { /[,{}]/ } @only;
    my $file    = build_path("$root$includeonly_suffix");
    my $content = @only ? '\includeonly{' . join(',', @only) . "}\n" : $includeonly_all;
    return 0 if file_read($file) eq $content;
    file_write($file, $content);
    return 1;
}

# the chapters NOTES_ONLY names
sub only_units {
    my ($source) = @_;
    die "latexmkrc: NOTES_ONLY is empty\n" unless length($ENV{NOTES_ONLY} // '');
    my %units = include_units(tex_files($source), sort glob('*.sty'));
    die "latexmkrc: $source includes no chapter\n" unless %units;
    my @parts = grep { $_ ne '' } map { s/^\s+|\s+$//gr } split /,/, $ENV{NOTES_ONLY};
    my @unmatched = grep { my $part = $_; !grep { unit_matches($_, $part) } keys %units } @parts;
    die "latexmkrc: NOTES_ONLY names no included chapter: " . join(', ', @unmatched) . "\n" if @unmatched;
    return grep { my $unit = $_; grep { unit_matches($unit, $_) } @parts } sort keys %units;
}

# before latexmk compares the inputs, so the pass needs no rerun; the .fls leaves the file out, so a changed choice forces it
unless ($continuous) {
    for my $job (@build_jobs) {
        next unless $ENV{NOTES_ONLY} || -e build_path("$job$includeonly_suffix");
        # a NOTES_ONLY naming no chapter fails in the pass, which prints why
        my @only = eval { $ENV{NOTES_ONLY} ? only_units("$job.tex") : () };
        next if $@;
        $go_mode = 3 if includeonly_write($job, @only);
    }
}

# these change with the choice of chapters, and no pass reads them back for the text
$hash_calc_ignore_pattern{'aux'} = '^\\\\(BKM\@entry|def\\\\\@LN\@column|gdef \\\\\@abspage\@last|header\@card(?:begin|end))';

sub include_units {
    my @files = @_;
    die "latexmkrc: no file to read chapters from\n" unless @files;
    my %units;
    for my $file (@files) {
        my $code = tex_read($file);
        while ($code =~ /\\include\s*\{([^}]+)\}/g) {
            (my $unit = $1) =~ s/^\s+|\s+$|\.tex$//g;
            $units{$unit} = "./$unit.tex";
        }
    }
    die "latexmkrc: a chapter has no name\n" if grep { $_ eq '' } keys %units;
    return %units;
}

sub partial_select {
    my ($source) = @_;
    die "latexmkrc: $source is missing\n" unless -e $source;
    my $root   = basename($source, '.tex');
    my @files  = (tex_files($source), sort glob('*.sty'));
    my %units  = include_units(@files);
    die "latexmkrc: $source is not among its own files\n" unless @files;
    my %unit_of = reverse %units;
    my %mtime  = map { $_ => (stat $_)[9] // 0 } @files;

    my %state;
    my @previous;
    my $partial_file = build_path("$root$partial_suffix");
    for (split /\n/, file_read($partial_file)) {
        if (/^only (.*)$/) { @previous = split / /, $1 }
        elsif (/^(\S+) (.+)$/) { $state{$2} = $1 }
    }

    my @only;
    if ($ENV{NOTES_ONLY}) {
        @only = only_units($source);
    } elsif ($preview_continuous_mode && %state && !$partial_off) {
        my @changed = grep { ($state{$_} // '') ne $mtime{$_} } @files;
        # pdflatex's later passes of one save see no change and keep the choice of the first
        @only = !@changed                          ? @previous
              : (grep { !$unit_of{$_} } @changed)  ? ()
              :                                      sort map { $unit_of{$_} } @changed;
    }

    die "latexmkrc: a chosen chapter is not included\n" if grep { !$units{$_} } @only;
    file_write($partial_file, 'only ' . join(' ', @only) . "\n" . join('', map { "$mtime{$_} $_\n" } @files));
    includeonly_write($root, @only);
    $partial_active = @only ? 1 : 0;
    print 'latexmkrc: typesetting only ', join(', ', @only), "\n" if @only;
}

# pdflatex makes no directory for a chapter's aux, and -file-line-error words the failure so that latexmk does not either
sub aux_directories_make {
    my ($source) = @_;
    die "latexmkrc: $source is missing\n" unless -e $source;
    my %units = include_units(tex_files($source));
    die "latexmkrc: a chapter lies outside the project\n" if grep { m{^/|(?:^|/)\.\.(?:/|$)} } keys %units;
    make_path(map { build_path(dirname($_)) } keys %units);
}

# whether the components of <part>, a trailing slash, a ./ and .tex dropped, run consecutively through the unit's path
sub unit_matches {
    my ($unit, $part) = @_;
    die "latexmkrc: no chapter to match\n" unless length $unit;
    my $want = join '/', grep { $_ ne '' && $_ ne '.' } split m{/}, $part =~ s/\.tex$//r;
    return $want ne '' && index("/$unit/", "/$want/") >= 0;
}

# ---- revision ---------------------------------------------------------------

# rewritten only when it changes, as latexmk reruns for a changed input
my $revision_file = build_path('revision.tex');

sub revision_write {
    my $hash = `git rev-parse --short HEAD 2>/dev/null` // '';
    chomp $hash;
    return if $? != 0 || $hash eq '';
    die "latexmkrc: git gave no revision: $hash\n" unless $hash =~ /^[0-9a-f]{4,40}$/;
    my $status = `git status --porcelain -- . 2>/dev/null` // '';
    my $revision = $hash . ($status ne '' ? '+' : '');
    file_replace($revision_file, $revision) unless file_read($revision_file) eq $revision;
}

# scripts/build.nu runs this once on its own, so its html passes can start beside latexmk's
sub header_prepare {
    my ($source) = @_;
    die "latexmkrc: $source is missing\n" unless -e $source;
    my $preamble = preamble_read($source);
    die "latexmkrc: $source has no preamble\n" unless length $preamble;
    ids_stamp($source) if grep { $_ eq 'ids' } header_options($preamble);
    revision_write();
    graphs_layout();
    return $preamble;
}

sub header_pdflatex {
    my @options = @_;
    my $source  = pop @options;
    die "latexmkrc: latexmk named no source\n" unless length $source;
    my $fmt_name;
    my $ok = eval {
        my $preamble = header_prepare($source);
        $fmt_name = preamble_format($source, $preamble, @options) unless $header_lualatex;
        partial_select($source);
        aux_directories_make($source);
        1;
    };
    unless ($ok) {
        print $@;
        return 1;
    }
    my %given = map { (split /=/)[0] => 1 } @options;
    my @defaults = grep { !$given{(split /=/)[0]} } @default_options;
    my @engine = $header_lualatex ? ('lualatex', '-shell-escape')
                                  : ('pdflatex', "-fmt=" . basename($fmt_name // base_format()));
    die "latexmkrc: a main.tex with the ornaments has no use for a format\n" if $header_lualatex && defined $fmt_name;
    my $status = system(@engine, @defaults, @options, $source);

    # the format read the preamble's local inputs, so this run's .fls lacks them and -pvc would miss an edit to one
    my $fls_file = ($aux_dir ? "$aux_dir/" : '') . basename($source, '.tex') . '.fls';
    if (-e $fls_file) {
        # the formats, dumped just before, would make latexmk rerun the book, so their inputs stand in, and each .dot for its layout
        my @lines = map { s{^INPUT (?:\./)?\Q$build_directory\E/(.+)\.tikz$}{INPUT ./$1.dot}r }
                    grep { !/^INPUT .*\.(?:fmt|includeonly)$/ } split /^/m, file_read($fls_file);
        die "latexmkrc: $fls_file records nothing\n" unless @lines;
        push @lines, map { "INPUT ./$_\n" } preamble_inputs($fmt_name) if defined $fmt_name;
        file_write($fls_file, join '', @lines);
    }
    # a project keeps its typeset pdf beside its source, where its shape tracks it
    my $pdf_file = build_path(basename($source, '.tex') . '.pdf');
    copy($pdf_file, basename($pdf_file)) or die "cannot copy $pdf_file: $!\n"
        if $config_directory eq '.' && $status == 0 && -e $pdf_file;
    return $status;
}

# ---- index and glossaries ---------------------------------------------------

$makeindex = 'internal notes_makeindex %O -o %D %S';

sub notes_makeindex {
    my ($dest) = map { $_[$_ + 1] } grep { $_[$_] eq '-o' } 0 .. $#_ - 1;
    die "latexmkrc: makeindex needs its arguments\n" unless @_;
    # a first run has no index to keep, and latexmk counts a missing .ind as a failed rule
    if ($partial_active && defined $dest && -e $dest) {
        print "latexmkrc: partial run, keeping the index of the last full run\n";
        return 0;
    }
    return system('makeindex', @_);
}

add_cus_dep('glo', 'gls', 0, 'makeglossaries');

sub makeglossaries {
    die "latexmkrc: no glossary to make\n" unless length($_[0] // '');
    if ($partial_active && -e "$_[0].gls") {
        print "latexmkrc: partial run, keeping the glossary of the last full run\n";
        return 0;
    }
    my ($base_name, $path) = fileparse($_[0]);
    die "latexmkrc: a glossary needs its document's name\n" unless length $base_name;
    my $status = system('makeglossaries', '-q', '-d', $path, $base_name);
    return $status if $status != 0;
    # with no entries makeglossaries writes nothing, which latexmk takes as a failure
    file_write("$_[0].gls", '') unless -e "$_[0].gls";
    die "latexmkrc: $_[0].gls is missing\n" unless -e "$_[0].gls";
    return 0;
}

# ---- graphs -----------------------------------------------------------------

# laid out again only when the .dot changed, which the layout's first line records
my @graph_sources = grep { -d } ('parts', 'src');

sub graphs_layout {
    return unless @graph_sources;
    my @dots;
    find({ wanted => sub { push @dots, $File::Find::name if /\.dot$/ }, no_chdir => 1 }, @graph_sources);
    for my $dot (sort @dots) {
        (my $base = $dot) =~ s/\.dot$//;
        my $tikz = build_path("$base.tikz");
        my $head = "% generated from $dot (md5 " . md5_hex(file_read($dot)) . ") by .latexmkrc, do not edit\n";
        next if index(file_read($tikz), $head) == 0;
        make_path(dirname($tikz));
        die "latexmkrc: cannot lay out $dot\n" if graph_layout($base, $tikz, $head);
        die "latexmkrc: $tikz does not name its source\n" unless index(file_read($tikz), $head) == 0;
    }
}

# graphviz only parses, its own layout overflows the page; neato with the dot engine, as dot on PATH may be another tool
my @graph_dot_command          = ('neato', '-Kdot', '-Tjson', '-Nfontsize=1');
my $graph_node_gap_in          = 0.25;    # graphviz nodesep default
my $graph_rank_gap_in          = 0.5;     # graphviz ranksep default
my $graph_rank_width_unbounded = 9**9;
my $graph_sweeps               = 24;      # barycenter ordering passes
my $graph_relaxation           = 40;      # x smoothing passes
my $graph_reorders             = 4;       # re-sorts of each rank by neighbour pull
my $graph_deadband_in          = 0.05;    # smallest pull difference that may re-sort a rank
my $graph_port_gap_in          = 0.08;    # between edge ends on one node border
my $graph_lane_gap_in          = 0.06;    # between a long edge and anything beside it
my $graph_lane_weight          = 8;       # keeps long edges straight against node pull
my $graph_text_inset_in        = 0.04;
my $graph_epsilon_in           = 1e-6;    # rounding of the relaxation

# weighted least squares nondecreasing fit of [target, weight] pairs, pooling adjacent violators
sub graph_isotonic {
    my ($points) = @_;
    die "latexmkrc: nothing to fit\n" unless @$points;
    die "latexmkrc: a fit's weight is not positive\n" if grep { $_->[1] <= 0 } @$points;
    my @blocks;    # [weighted sum, weight, count]
    for my $point (@$points) {
        push @blocks, [$point->[0] * $point->[1], $point->[1], 1];
        while (@blocks > 1 && $blocks[-2][0] / $blocks[-2][1] > $blocks[-1][0] / $blocks[-1][1]) {
            my $last = pop @blocks;
            $blocks[-1][$_] += $last->[$_] for 0 .. 2;
        }
    }
    return map { my $mean = $_->[0] / $_->[1]; map { $mean } 1 .. $_->[2] } @blocks;
}

sub graph_mean {
    die "latexmkrc: no mean of nothing\n" unless @_;
    return sum(@_) / @_;
}

# long as one sequence, dot's output to the tikz, each step reading the tables the ones before it filled
sub graph_layout {
    my ($base, $tikz, $head) = @_;
    die "latexmkrc: $base.dot is missing\n" unless -e "$base.dot";
    require JSON::PP;
    my $json = '';
    if (open(my $fh, '-|', @graph_dot_command, "$base.dot")) {
        local $/;
        $json = <$fh> // '';
        close($fh);
    }
    if ($json eq '' || $? != 0) {
        print "latexmkrc: $graph_dot_command[0] failed on $base.dot, is graphviz installed?\n";
        return 1;
    }
    my $graph = eval { JSON::PP::decode_json($json) };
    unless ($graph) {
        print "latexmkrc: cannot read dot output for $base.dot: $@";
        return 1;
    }
    my $node_gap   = $graph->{nodesep}   // $graph_node_gap_in;
    my $rank_gap   = $graph->{ranksep}   // $graph_rank_gap_in;
    my $rank_width = $graph->{rankwidth} // $graph_rank_width_unbounded;
    my $page       = $graph->{maxwidth}  // 0;

    my (@names, %node, %name_of, %up, %down);
    for my $object (@{ $graph->{objects} // [] }) {
        next if !defined $object->{pos} || defined $object->{bb};    # subgraphs
        push @names, $object->{name};
        ($node{ $object->{name} }, $name_of{ $object->{_gvid} }) = ($object, $object->{name});
        ($up{ $object->{name} }, $down{ $object->{name} }) = ([], []);
    }
    die "latexmkrc: $base.dot has no node\n" unless @names;
    my %order = map { $names[$_] => $_ } 0 .. $#names;
    my @edges = map { [$name_of{ $_->{tail} }, $name_of{ $_->{head} }] } @{ $graph->{edges} // [] };
    die "latexmkrc: an edge of $base.dot ends at no node\n" if grep { !defined $_->[0] || !defined $_->[1] } @edges;
    for my $edge (@edges) {
        push @{ $down{ $edge->[0] } }, $edge->[1];
        push @{ $up{ $edge->[1] } }, $edge->[0];
    }
    my %width  = map { $_ => $node{$_}{width} } @names;
    my %height = map { $_ => $node{$_}{height} } @names;

    my %indegree = map { $_ => scalar @{ $up{$_} } } @names;
    my @free     = grep { !$indegree{$_} } @names;
    my @sorted;
    while (defined(my $name = shift @free)) {
        push @sorted, $name;
        for my $next (@{ $down{$name} }) { push @free, $next unless --$indegree{$next} }
    }
    if (@sorted < @names) {
        print "latexmkrc: $base.dot has a cycle\n";
        return 1;
    }

    my (%chain, %rank, @count);
    $chain{$_} = 1 + max(0, @chain{ @{ $down{$_} } }) for reverse @sorted;
    while (keys %rank < @names) {
        my @ready = grep { my $name = $_; !defined $rank{$name} && !grep { !defined $rank{$_} } @{ $up{$name} } } @names;
        my ($name) = sort { $chain{$b} <=> $chain{$a} || $order{$a} <=> $order{$b} } @ready;
        my $rank = max(-1, map { $rank{$_} } @{ $up{$name} }) + 1;
        $rank++ while ($count[$rank] // 0) >= $rank_width;
        $count[ $rank{$name} = $rank ]++;
    }
    die "latexmkrc: an edge of $base.dot runs up\n" if grep { $rank{ $_->[0] } >= $rank{ $_->[1] } } @edges;
    for (my $moved = 1; $moved;) {
        $moved = 0;
        for my $name (@names) {
            my $low    = max(-1, map { $rank{$_} } @{ $up{$name} }) + 1;
            my $high   = min($#count + 1, map { $rank{$_} } @{ $down{$name} }) - 1;
            my $length = sub { my ($at) = @_; sum(0, map { abs($at - $rank{$_}) } @{ $up{$name} }, @{ $down{$name} }) };
            my ($best) = sort { $length->($a) <=> $length->($b) } grep { $_ == $rank{$name} || ($count[$_] // 0) < $rank_width } $low .. $high;
            next if $length->($best) >= $length->($rank{$name});
            $count[ $rank{$name} ]--;
            $count[ $rank{$name} = $best ]++;
            $moved = 1;
        }
    }

    die "latexmkrc: a rank of $base.dot is overfull\n" if grep { ($_ // 0) > $rank_width } @count;
    my (@layers, %item_up, %item_down, %item_rank, @paths);
    push @{ $layers[ $rank{$_} ] }, $_ for @names;
    $item_rank{$_} = $rank{$_} for @names;
    for my $index (0 .. $#edges) {
        my ($tail, $head) = @{ $edges[$index] };
        my @path = ($tail, (map { "~$index~$_" } $rank{$tail} + 1 .. $rank{$head} - 1), $head);
        for my $gap (@path[1 .. $#path - 1]) {
            ($item_rank{$gap}, $width{$gap}, $height{$gap}) = ((split /~/, $gap)[2], 0, 0);
            push @{ $layers[ $item_rank{$gap} ] }, $gap;
        }
        push @{ $item_down{ $path[$_] } }, $path[ $_ + 1 ] for 0 .. $#path - 1;
        push @{ $item_up{ $path[$_] } }, $path[ $_ - 1 ] for 1 .. $#path;
        push @paths, \@path;
    }
    $item_up{$_} //= [] for keys %item_rank;
    $item_down{$_} //= [] for keys %item_rank;

    die "latexmkrc: a rank of $base.dot is empty\n" if grep { !$_ || !@$_ } @layers;
    die "latexmkrc: an edge of $base.dot has no path\n" unless @paths == @edges;
    my %position;
    my $number    = sub { @position{ @{ $_[0] } } = 0 .. $#{ $_[0] } };
    my $crossings = sub {
        my $count = 0;
        for my $layer (@layers) {
            my @pairs = map { my $item = $_; map { [$position{$item}, $position{$_}] } @{ $item_down{$item} } } @$layer;
            for my $i (0 .. $#pairs) { $count += grep { ($pairs[$i][0] - $_->[0]) * ($pairs[$i][1] - $_->[1]) < 0 } @pairs[$i + 1 .. $#pairs] }
        }
        return $count;
    };
    my $sweep = sub {
        my ($layer, $near) = @_;
        my %key = map { my @near = @{ $near->{$_} }; $_ => @near ? graph_mean(@position{@near}) : $position{$_} } @$layer;
        @$layer = sort { $key{$a} <=> $key{$b} || $position{$a} <=> $position{$b} } @$layer;
        $number->($layer);
    };
    $number->($_) for @layers;
    $sweep->($layers[$_], \%item_up) for 1 .. $#layers;
    my ($fewest, @best) = ($crossings->(), map { [@$_] } @layers);
    die "latexmkrc: the sweeps of $base.dot lost a rank\n" unless @best == @layers;
    for (1 .. $graph_sweeps) {
        $sweep->($layers[$_], \%item_up)   for 1 .. $#layers;
        $sweep->($layers[$_], \%item_down) for reverse 0 .. $#layers - 1;
        my $count = $crossings->();
        ($fewest, @best) = ($count, map { [@$_] } @layers) if $count < $fewest;
    }
    @layers = @best;
    $number->($_) for @layers;
    for (my $better = 1; $better;) {
        $better = 0;
        for my $layer (@layers) {
            for my $i (0 .. $#$layer - 1) {
                @$layer[ $i, $i + 1 ] = @$layer[ $i + 1, $i ];
                $number->($layer);
                my $count = $crossings->();
                if ($count < $fewest) { ($fewest, $better) = ($count, 1); next }
                @$layer[ $i, $i + 1 ] = @$layer[ $i + 1, $i ];
                $number->($layer);
            }
        }
    }

    die "latexmkrc: the sweeps of $base.dot miscounted\n" unless $crossings->() == $fewest;
    my (%x, %offset, %low, %high);
    my $target = sub { my @near = (@{ $item_up{ $_[0] } }, @{ $item_down{ $_[0] } }); @near ? graph_mean(@x{@near}) : $x{ $_[0] } };
    my $gap    = sub { ($width{ $_[0] } + $width{ $_[1] }) / 2 + ($width{ $_[0] } && $width{ $_[1] } ? $node_gap : $graph_lane_gap_in) };
    my $place  = sub {
        for my $layer (@layers) {
            my $at = 0;
            $offset{ $layer->[$_] } = $_ ? ($at += $gap->(@$layer[ $_ - 1, $_ ])) : 0 for 0 .. $#$layer;
            my $span = $at + ($width{ $layer->[0] } + $width{ $layer->[-1] }) / 2;
            $page = max($page, $span);
        }
        for my $layer (@layers) {
            my $last = $offset{ $layer->[-1] };
            for my $item (@$layer) {
                $low{$item}  = $width{ $layer->[0] } / 2 + $offset{$item};
                $high{$item} = $page - $width{ $layer->[-1] } / 2 - ($last - $offset{$item});
                $x{$item} //= ($low{$item} + $high{$item}) / 2;
            }
        }
        for my $pass (1 .. $graph_relaxation) {
            for my $layer ($pass % 2 ? @layers : reverse @layers) {
                my @fit = graph_isotonic([map { [$target->($_) - $offset{$_}, $width{$_} ? 1 : $graph_lane_weight] } @$layer]);
                for my $i (0 .. $#$layer) {
                    my ($item, $at) = ($layer->[$i], $fit[$i] + $offset{ $layer->[$i] });
                    $x{$item} = max($low{$item}, min($high{$item}, $at));
                }
            }
        }
    };
    $place->();
    for (1 .. $graph_reorders) {
        for my $layer (@layers) {
            # a pull difference below the deadband is relaxation residue, not structure
            my %key = map { $_ => int($target->($_) / $graph_deadband_in + 0.5) } @$layer;
            my %at;
            @at{@$layer} = 0 .. $#$layer;
            my @was = @$layer;
            @$layer = sort { $key{$a} <=> $key{$b} || $at{$a} <=> $at{$b} } @$layer;
            # a pull may shorten edges but never undo the crossings the sweeps removed
            $number->($layer);
            if ($crossings->() > $fewest) { @$layer = @was; $number->($layer) }
        }
        $place->();
    }

    die "latexmkrc: a node of $base.dot lies off the page\n"
        if grep { $x{$_} < -$graph_epsilon_in || $x{$_} > $page + $graph_epsilon_in } keys %item_rank;
    my (@top, @bottom, %y);
    for my $rank (0 .. $#layers) {
        my $row = max(map { $height{$_} } @{ $layers[$rank] });
        $bottom[$rank] = ($top[$rank] //= 0) - $row;
        $top[ $rank + 1 ] = $bottom[$rank] - $rank_gap;
        $y{$_} = $top[$rank] - $height{$_} / 2 for @{ $layers[$rank] };
    }
    my (@from, @to);
    for my $name (@names) {
        for my $side ([0, \@from, 1], [-1, \@to, -2]) {
            my ($end, $ports, $next) = @$side;
            my @mine  = sort { $x{ $paths[$a][$next] } <=> $x{ $paths[$b][$next] } } grep { $paths[$_][$end] eq $name } 0 .. $#paths;
            my $space = min($width{$name} / (@mine + 1), $graph_port_gap_in);
            $ports->[ $mine[$_] ] = $x{$name} + ($_ - $#mine / 2) * $space for 0 .. $#mine;
        }
    }

    my @lines;
    my $point = sub { sprintf('(%.3fin,%.3fin)', @_) };
    for my $index (0 .. $#paths) {
        my @path   = @{ $paths[$index] };
        my @points = ([$from[$index], $y{ $path[0] } - $height{ $path[0] } / 2],
                      (map { ([$x{$_}, $top[ $item_rank{$_} ]], [$x{$_}, $bottom[ $item_rank{$_} ]]) } @path[1 .. $#path - 1]),
                      [$to[$index], $y{ $path[-1] } + $height{ $path[-1] } / 2]);
        my $draw   = $point->(@{ $points[0] });
        for my $i (1 .. $#points) {
            my ($start, $end) = @points[ $i - 1, $i ];
            my $bend = ($start->[1] - $end->[1]) / 2;
            $draw .= ' .. controls ' . $point->($start->[0], $start->[1] - $bend)
                   . ' and ' . $point->($end->[0], $end->[1] + $bend) . ' .. ' . $point->(@$end);
        }
        push @lines, "\\draw[graph edge] $draw;";
    }
    for my $name (@names) {
        my $object = $node{$name};
        my $label  = !defined $object->{label} || $object->{label} eq '\N' ? $name : $object->{label};
        # each of the space separated classes is a tikz style graph <class>
        my $class  = join '', map { ", graph $_" } split ' ', $object->{class} // '';
        push @lines, sprintf('\node[graph node%s, minimum width=%sin, minimum height=%sin, text width=%.3fin] (%s) at %s {\graphnodetext{%s}{%s}};',
            $class, $width{$name}, $height{$name}, $width{$name} - $graph_text_inset_in, $name, $point->($x{$name}, $y{$name}), $name, $label);
    }

    die "latexmkrc: $base.dot lost a line\n" unless @lines == @paths + @names;
    file_write($tikz, join '', $head, map { "$_\n" } @lines);
    return 0;
}

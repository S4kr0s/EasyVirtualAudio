#!/bin/sh
# Checks the app's string tables against the source:
#  - every localizable literal (String(localized:) and SwiftUI titles) has an English and a
#    German entry, and neither table has keys the source no longer uses;
#  - no user-facing text is passed as a plain String where SwiftUI would show it verbatim;
#  - with a folder of the compiler's .stringsdata (make check-strings builds it with
#    -emit-localized-strings), every key the compiler emits for App/, with its exact format
#    specifiers (%lld, %@ …), is in both tables. The source scan alone can't see the types.
# Usage: scripts/check-strings.sh [stringsdata folder]   (make check-strings)
set -eu
STRINGSDATA="${1:-}"
[ -z "$STRINGSDATA" ] || STRINGSDATA=$(cd "$STRINGSDATA" && pwd)
cd "$(dirname "$0")/.."
export STRINGSDATA ROOT="$PWD"
exec /usr/bin/perl -CSD -w - App/UI App/Core <<'PERL'
use strict;
use JSON::PP;
use File::Find;
my @files;
find(sub { push @files, $File::Find::name if /\.swift$/ }, @ARGV);
my $interp = qr/\\\((?:[^()]++|(\((?:[^()]++|(?-1))*\)))*\)/;   # \( ... ) with nested parens
my $lit    = qr/"((?:[^"\\]|\\[^(]|$interp)*)"/;
my $swiftui = qr/(?:\bText|\bButton|\bToggle|\bPicker|\bLabeledContent|\bTextField|\bLabel|\bStepper|\bSection|\bContentUnavailableView|\.help|\.accessibilityLabel|\.confirmationDialog|\.navigationTitle|\bMenu|\bLink|\bProgressView|\bGroupBox|\bDisclosureGroup|\bSecureField|\bWindow|\bWindowGroup|\bMenuBarExtra|\.alert|\.navigationSubtitle|\.accessibilityHint|\.accessibilityValue|\.badge)\(\s*/;
# Labelled arguments that SwiftUI and EasyKit show as text (LabeledContent(value:), AboutInfo(…)).
# Only an argument in a call ("(" or "," before it) whose value starts lowercase: a type
# (Binding(…), String?) or a $binding is not display text.
my $textarg = qr/[(,]\s*(?:value|title|subtitle|message|label|disclaimer|description|prompt|placeholder|caption|summary|detail|hint|tagline)\s*:\s*/;
my (%used, @problems);
sub norm { my $k = shift; $k =~ s/$interp/%/g; $k =~ s/\\"/"/g; $k =~ s/\\n/\n/g; return $k; }
for my $f (sort @files) {
    open my $fh, '<:encoding(UTF-8)', $f or die "$f: $!";
    my $n = 0;
    my $prev = '';
    while (my $line = <$fh>) {
        $n++;
        my $above = $prev;
        $prev = $line;
        next if $line =~ m{^\s*//};
        # The sink rule: a display call whose text is not a literal here (a variable, a property,
        # a function's result) shows a String verbatim. Wherever that text comes from (a computed
        # property, a switch, a default value), the call carries "// l10n: <where it is
        # localized, or why it is user data>" on its line or the one above, so a reviewer sees
        # each such claim. String(localized:) as the whole argument needs no marker.
        # The marker covers its own line, or the line below a comment that holds only the marker.
        if ($f =~ m{App/UI/} && $line !~ m{//\s*l10n:} && $above !~ m{^\s*//\s*l10n:}) {
            # A call broken after "(" has its argument on this line.
            my $text = ($above =~ /$swiftui$/ ? "Text(" : "") . $line;
            (my $code = $text) =~ s{\s//.*$}{};
            if ($code =~ /$swiftui(?:verbatim:\s*)?(?=[A-Za-z_(\$])(?!\w+:\s)(?!String\(localized:)/
                || $code =~ /$swiftui(?:verbatim:\s*)?$lit\s*\+/
                || $code =~ /$textarg(?=[a-z_(])/) {
                push @problems, "$f:$n: display text from a non-literal; mark where it is localized with // l10n: <source>";
            }
        }
        while ($line =~ /String\(localized:\s*$lit/g) { $used{norm($1)} //= "$f:$n"; }
        while ($line =~ /$swiftui$lit/g) {
            my $k = norm($1);
            $used{$k} //= "$f:$n" if $k =~ /\p{L}{2}/;
        }
        (my $bare = $line) =~ s/$interp//g;
        next if $bare =~ /systemName|systemImage:|symbol/;
        push @problems, "$f:$n: Text(verbatim:) with words; use a localized key" if $bare =~ /Text\(verbatim:\s*"[^"]*\p{L}{2}/;
        push @problems, "$f:$n: bare literal in a ternary; wrap each branch in String(localized:)"
            if $bare =~ /\?\s*"(?=[^"]*\p{L}{2})[^"]*[\p{Lu} ][^"]*"\s*:\s*"/ && $bare !~ /String\(localized:/;
        # Display properties live in App/UI; a literal with a space is a sentence, not an identifier.
        push @problems, "$f:$n: display text returned as a bare literal; use String(localized:)"
            if $bare =~ /\breturn\s+"[^"]*\p{L}\s\p{L}/ && $f =~ m{App/UI/};
        # A sentence or a capitalized word kept in a String and shown later (Text(title)) is
        # displayed verbatim.
        push @problems, "$f:$n: display text stored as a bare literal; use String(localized:)"
            if $bare =~ /(?:\b(?:let|var)\s+\w+(?:\s*:\s*String\??)?\s*=|\?\?)\s*"(?:[^"]*\p{L}\s\p{L}|\p{Lu}\p{Ll}+[.!…]?")/ && $f =~ m{App/UI/};
    }
}
# Any word literal stored in a name that App/UI passes to a display call (Text(name),
# Button(name), value: name, ...) is shown verbatim, whatever its case ("retry" as much as
# "Retry"), whatever // l10n: marker the call carries, and whichever file holds the literal.
# A stored value (= "...") and a computed one ({ "..." } or { return "..." }) count alike.
my %shown;
my %src;
for my $f (sort @files) {
    open my $fh, '<:encoding(UTF-8)', $f or die "$f: $!";
    $src{$f} = [<$fh>];
    next unless $f =~ m{App/UI/};
    for my $s (@{$src{$f}}) {
        # A display call fed by a non-literal names its source in its // l10n: marker.
        $shown{$1} = 1 if $s =~ m{//\s*l10n:\s*(?:\w+\.)*([a-z_]\w*)\b(?!\()};
        (my $c = $s) =~ s{\s//.*$}{};
        $shown{$1} = 1 while $c =~ /$swiftui(?:verbatim:\s*)?(?:\w+\.)*([A-Za-z_]\w*)\s*[,)]/g;
        $shown{$1} = 1 while $c =~ /$textarg(?:\w+\.)*([A-Za-z_]\w*)\s*[,)]/g;
    }
}
# The whole file is scanned at once, so a literal on its own line in a { ... } body counts too.
for my $f (sort @files) {
    my $text = join '', map { (my $l = $_) =~ s{^\s*//.*}{}; $l =~ s{\s//.*}{}; $l } @{$src{$f}};
    while ($text =~ /\b(?:(?:let|var)\s+)?([A-Za-z_]\w*)(?:\s*:\s*String\??)?\s*(?:=|\{\s*(?:return\s+)?)\s*"([^"\n]*)"/g) {
        my ($name, $lit, $pos) = ($1, $2, $-[2]);
        next unless $shown{$name} && $lit =~ /\p{L}{2}/;
        my $line = 1 + (() = substr($text, 0, $pos) =~ /\n/g);
        push @problems, "$f:$line: \"$lit\" is shown through $name verbatim; use String(localized:)";
    }
}
# A computed String property or String function that is shown (driverButtonTitle above) may
# return its text from any branch (if, switch, ternary): every literal with words in its body
# must be localized.
for my $f (sort @files) {
    my $text = join '', map { (my $l = $_) =~ s{^\s*//.*}{}; $l =~ s{\s//.*}{}; $l } @{$src{$f}};
    while ($text =~ /\b(?:var\s+([A-Za-z_]\w*)\s*:|func\s+([A-Za-z_]\w*)\s*\([^)]*\)\s*->)\s*String\??\s*(\{((?:[^{}]++|(?3))*)\})/g) {
        my ($name, $body, $start) = ($1 // $2, $4, $-[4]);
        next unless $shown{$name};
        (my $plain = $body) =~ s/String\(\s*localized:\s*$lit|\bcomment:\s*$lit/' ' x length($&)/ge;
        while ($plain =~ /$lit/g) {
            my ($l, $pos) = ($1, $start + $-[0]);
            (my $words = $l) =~ s/$interp//g;
            next unless $words =~ /\p{L}{2}/;
            my $line = 1 + (() = substr($text, 0, $pos) =~ /\n/g);
            push @problems, "$f:$line: \"$l\" is shown through $name verbatim; use String(localized:)";
        }
    }
}
sub table {
    my ($path, $raw) = @_; my %t;
    open my $fh, '<:encoding(UTF-8)', $path or die "$path: $!";
    local $/; my $s = <$fh>;
    $s =~ s{/\*.*?\*/}{}gs;
    while ($s =~ /"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;/g) {
        my ($k, $v) = ($1, $2);
        for ($k, $v) { s/\\"/"/g; s/\\n/\n/g; }
        (my $nk = $k) =~ s/%(?:\d+\$)?(?:lld|ld|d|lf|f|@)/%/g;
        $t{$nk} = $v;
        $raw->{$k} = 1;
    }
    return \%t;
}
my (%rawen, %rawde);
my %tables = (en => table('App/Resources/en.lproj/Localizable.strings', \%rawen),
              de => table('App/Resources/de.lproj/Localizable.strings', \%rawde));
# The source only shows "%" for an interpolation, so the tables must agree on the exact
# format specifiers among themselves (a %@ in one and %lld in the other never both match).
for my $k (sort keys %rawen) { push @problems, "de: no entry for the exact key \"$k\"" unless $rawde{$k}; }
for my $k (sort keys %rawde) { push @problems, "en: no entry for the exact key \"$k\"" unless $rawen{$k}; }
for my $lang (sort keys %tables) {
    for my $k (sort keys %used) {
        push @problems, "$used{$k}: no $lang entry for \"$k\"" unless exists $tables{$lang}{$k};
    }
    for my $k (sort keys %{$tables{$lang}}) {
        push @problems, "$lang: unused key \"$k\"" unless exists $used{$k};
    }
}
if ($ENV{STRINGSDATA}) {
    my $n = 0;
    for my $f (sort glob("$ENV{STRINGSDATA}/*.stringsdata")) {
        open my $fh, '<:raw', $f or die "$f: $!";
        my $d = decode_json(do { local $/; <$fh> });
        next unless index($d->{source}, "$ENV{ROOT}/App/") == 0 && -e $d->{source}; # skip deleted files
        (my $src = $d->{source}) =~ s/^\Q$ENV{ROOT}\E\///;
        for my $e (@{ $d->{tables}{Localizable} || [] }) {
            my $k = $e->{key}; $n++;
            (my $words = $k) =~ s/%(?:\d+\$)?(?:lld|ld|d|lf|f|@)//g;
            next unless $words =~ /\p{L}{2}/; # "%lld–%lld", "—": nothing to translate
            for my $lang (['en', \%rawen], ['de', \%rawde]) {
                push @problems, "$src:$e->{location}{startingLine}: no $lang->[0] entry for the compiled key \"$k\""
                    unless $lang->[1]{$k};
            }
        }
    }
    push @problems, "no compiler keys for App/ in $ENV{STRINGSDATA}" unless $n;
}
if (@problems) { print "$_\n" for @problems; printf "check-strings: %d problem(s)\n", scalar @problems; exit 1; }
printf "check-strings: %d keys, en and de complete\n", scalar keys %used;
PERL

package PDL::IO::Zarr::Store;

# ディレクトリに置いた Zarr の保存先(キー = ディレクトリからの相対パス)。
# PDL に依存しない(ファイルの層)。

use strict;
use warnings;
use Carp qw(croak);
use File::Path qw(make_path remove_tree);
use File::Spec;

our $VERSION = '0.01';

sub new {
    my ($class, $root) = @_;
    croak "no store path given" unless defined $root && length $root;
    return bless { root => $root }, $class;
}

sub root { $_[0]{root} }

sub path { my ($s, $key) = @_; File::Spec->catfile($s->{root}, split m{/}, $key) }

# get($key) -> バイト列。無ければ undef
sub get {
    my ($s, $key) = @_;
    my $p = $s->path($key);
    open(my $fh, '<:raw', $p) or return undef;
    local $/;
    my $buf = <$fh>;
    close $fh;
    return $buf // '';
}

sub set {
    my ($s, $key, $bytes) = @_;
    my $p = $s->path($key);
    my (undef, $dir) = File::Spec->splitpath($p);
    $dir = File::Spec->catpath((File::Spec->splitpath($p))[0], $dir, '');
    make_path($dir) if length $dir && !-d $dir;
    my $tmp = "$p.tmp$$";
    open(my $fh, '>:raw', $tmp) or croak "$tmp: $!";
    print {$fh} $bytes or croak "$tmp: $!";
    close $fh or croak "$tmp: $!";
    rename($tmp, $p) or croak "rename $tmp -> $p: $!";
}

sub exists { -e $_[0]->path($_[1]) }

# 配列を書き直す前に、前の zarr.json とチャンクを消す
sub clear_array {
    my ($s) = @_;
    my $r = $s->{root};
    return unless -d $r;
    unlink File::Spec->catfile($r, 'zarr.json');
    opendir(my $dh, $r) or croak "$r: $!";
    for my $e (readdir $dh) {
        next if $e eq '.' || $e eq '..';
        my $p = File::Spec->catfile($r, $e);
        if ($e eq 'c' && -d $p) { remove_tree($p) }
        elsif ($e =~ /^\d+(?:[.\/]\d+)*$/ && -f $p) { unlink $p }    # v2 形式のキー
    }
    closedir $dh;
}

1;

__END__

=head1 NAME

PDL::IO::Zarr::Store - directory store for Zarr arrays, without PDL

=cut

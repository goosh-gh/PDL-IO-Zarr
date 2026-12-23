package PDL::IO::Zarr::Store;

# ディレクトリに置いた Zarr の保存先(キー = ディレクトリからの相対パス)。
# PDL に依存しない(ファイルの層)。

use strict;
use warnings;
use Carp qw(croak);
use File::Path qw(make_path remove_tree);
use File::Spec;

our $VERSION = '0.03';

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

# reader($key) -> PDL::IO::Zarr::Store::Reader(size と read_at を持つ)。無ければ undef。
# シャードのインデックスと、必要な内側のチャンクだけを読むのに使う
sub reader {
    my ($s, $key) = @_;
    my $p = $s->path($key);
    open(my $fh, '<:raw', $p) or return undef;
    return bless { fh => $fh, size => -s $fh, path => $p }, 'PDL::IO::Zarr::Store::Reader';
}

package PDL::IO::Zarr::Store::Reader;
use Carp qw(croak);
sub size { $_[0]{size} }
# read_at($offset, $length) -> バイト列(ちょうど $length バイト。足りなければ croak)
sub read_at {
    my ($r, $off, $len) = @_;
    croak "$r->{path}: range $off+$len is outside the file ($r->{size} bytes)" if $off < 0 || $off + $len > $r->{size};
    sysseek($r->{fh}, $off, 0) or croak "$r->{path}: seek: $!";
    my ($buf, $got) = ('', 0);
    while ($got < $len) {
        my $k = sysread($r->{fh}, $buf, $len - $got, $got);
        croak "$r->{path}: read: $!" unless defined $k;
        croak "$r->{path}: short read" if $k == 0;
        $got += $k;
    }
    return $buf;
}
package PDL::IO::Zarr::Store;

# set($key, $bytes): 1 つのバイト列を書く。set_parts($key, \@parts): バイト列の配列を、つながずに
# 順に書いて 1 つのファイルにする(シャード 1 つ分の大きな文字列を作らないため)。どちらも一時ファイルに
# 書いてから rename する。バイト列は $_[2] のまま使い、写しを作らない
sub set       { my $s = shift; $s->_write($_[0], [\$_[1]]) }
sub set_parts { my ($s, $key, $parts) = @_; $s->_write($key, [map { \$_ } @$parts]) }

sub _write {
    my ($s, $key, $refs) = @_;
    my $p = $s->path($key);
    my (undef, $dir) = File::Spec->splitpath($p);
    $dir = File::Spec->catpath((File::Spec->splitpath($p))[0], $dir, '');
    make_path($dir) if length $dir && !-d $dir;
    my $tmp = "$p.tmp$$";
    open(my $fh, '>:raw', $tmp) or croak "$tmp: $!";
    for (@$refs) { print {$fh} $$_ or croak "$tmp: $!" }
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

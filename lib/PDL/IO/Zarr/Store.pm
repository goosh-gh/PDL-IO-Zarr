package PDL::IO::Zarr::Store;

# A Zarr store in a directory (key = path relative to the directory).
# Does not depend on PDL (the file layer).

use strict;
use warnings;
use Carp qw(croak);
use File::Path qw(make_path remove_tree);
use File::Spec;

our $VERSION = '0.041';

sub new {
    my ($class, $root) = @_;
    croak "no store path given" unless defined $root && length $root;
    return bless { root => $root }, $class;
}

sub root { $_[0]{root} }

sub path { my ($s, $key) = @_; File::Spec->catfile($s->{root}, split m{/}, $key) }

# get($key) -> bytes, or undef if there is none
sub get {
    my ($s, $key) = @_;
    my $p = $s->path($key);
    open(my $fh, '<:raw', $p) or return undef;
    local $/;
    my $buf = <$fh>;
    close $fh;
    return $buf // '';
}

# reader($key) -> PDL::IO::Zarr::Store::Reader (has size and read_at), or undef if there is none.
# Used to read only the index of a shard and the inner chunks that are needed
sub reader {
    my ($s, $key) = @_;
    my $p = $s->path($key);
    open(my $fh, '<:raw', $p) or return undef;
    return bless { fh => $fh, size => -s $fh, path => $p }, 'PDL::IO::Zarr::Store::Reader';
}

package PDL::IO::Zarr::Store::Reader;
use Carp qw(croak);
sub size { $_[0]{size} }
# read_at($offset, $length) -> bytes (exactly $length bytes; croaks if there are fewer)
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

# set($key, $bytes): writes one byte string. set_parts($key, \@parts): writes an array of byte strings one after
# another into one file, without joining them (no string as large as a shard). Both write to a temporary file
# and then rename it. The bytes are used as $_[2], without making a copy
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

# Removes the old zarr.json and chunks before the array is written again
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
        elsif ($e =~ /^\d+(?:[.\/]\d+)*$/ && -f $p) { unlink $p }    # keys of the v2 form
    }
    closedir $dh;
}

1;

__END__

=head1 NAME

PDL::IO::Zarr::Store - directory store for Zarr arrays, without PDL

=cut

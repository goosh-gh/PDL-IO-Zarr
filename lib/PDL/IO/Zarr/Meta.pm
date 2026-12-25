package PDL::IO::Zarr::Meta;

# Reads and writes the metadata of a Zarr v3 array (zarr.json), and builds chunk keys.
# Does not depend on PDL (the file layer). Shapes and chunk shapes are all kept in Zarr order (C order).

use strict;
use warnings;
use Carp qw(croak);
use JSON::PP ();

our $VERSION = '0.041';

# data_type => [name of the PDL type, bytes per element, number of components (2 for complex)]
our %DTYPE = (
    bool       => ['byte',      1, 1],
    int8       => ['sbyte',     1, 1],
    uint8      => ['byte',      1, 1],
    int16      => ['short',     2, 1],
    uint16     => ['ushort',    2, 1],
    int32      => ['long',      4, 1],
    uint32     => ['ulong',     4, 1],
    int64      => ['longlong',  8, 1],
    uint64     => ['ulonglong', 8, 1],
    float32    => ['float',     4, 1],
    float64    => ['double',    8, 1],
    complex64  => ['cfloat',    8, 2],
    complex128 => ['cdouble',  16, 2],
);

# name of the PDL type => data_type (used in writing; byte is uint8)
our %DTYPE_OF_PDL = map { $DTYPE{$_}[0] => $_ } grep { $_ ne 'bool' } keys %DTYPE;

# non-ASCII characters are written as \uXXXX (as zarr-python does; independent of the character encoding)
sub json { JSON::PP->new->canonical->pretty->allow_nonref->ascii }

# Makes string values and keys character strings. In a script without 'use utf8', a micro sign is UTF-8 bytes, so
# a byte string that has non-ASCII and is valid UTF-8 is decoded. Under 'use utf8' a micro sign (\xB5) is not valid
# UTF-8, so it is taken as a character as it is. Numbers are returned as they are (tested on a copy, not stringified)
sub _chars {
    my ($v) = @_;
    return $v unless defined $v;
    if (ref($v) eq 'HASH')  { return { map { _chars($_) => _chars($v->{$_}) } keys %$v } }
    if (ref($v) eq 'ARRAY') { return [map { _chars($_) } @$v] }
    return $v if ref $v;
    my $c = "$v";
    return $v unless $c =~ /[^\x00-\x7f]/;
    utf8::decode($c) unless $c =~ /[^\x00-\xff]/;    # unchanged if it is not valid UTF-8
    return $c;
}

# The JSON decoder for zarr.json: Cpanel::JSON::XS if installed (opening takes about 1/10 of the time: of the time to
# open a 1 h array and read a 30 s window, about 0.4 ms was parsing in JSON::PP), else JSON::PP.
# The environment variable PDL_IO_ZARR_JSON=pp forces JSON::PP (so that the tests can take both paths)
our $JSON_DECODER = do {
    my $pp = ($ENV{PDL_IO_ZARR_JSON} // '') eq 'pp';
    (!$pp && eval { require Cpanel::JSON::XS; 1 })
        ? Cpanel::JSON::XS->new->allow_nonref
        : JSON::PP->new->allow_nonref;
};

sub _is_uint_list {
    my ($x, $allow_empty) = @_;
    return 0 unless ref($x) eq 'ARRAY';
    return 0 if !@$x && !$allow_empty;
    for (@$x) { return 0 unless defined && !ref && /^\d+$/ }
    1;
}

# parse($json_text) -> checked hash
#   shape, chunk_shape (arrays in C order), data_type, pdl_type, itemsize, ncomp,
#   key_name ('default' or 'v2'), separator, fill_value (the value in zarr.json as it is),
#   codecs (the array in zarr.json as it is), dimension_names (C order, undef if absent), attributes
sub parse {
    my ($text, $where) = @_;
    $where //= 'zarr.json';
    # Decode the bytes of the file (UTF-8) to characters. Versions up to 0.03 wrote a micro sign under 'use utf8' as one byte;
    # such a file is not valid UTF-8, stays unchanged here and can still be read
    utf8::decode($text);
    my $m = eval { $JSON_DECODER->decode($text) };
    croak "$where: not valid JSON: $@" unless ref($m) eq 'HASH';
    my $fmt = $m->{zarr_format} // 'missing';
    croak "$where: zarr_format is $fmt (only Zarr format 3 is supported)" unless $fmt eq '3';
    my $nt = $m->{node_type} // 'missing';
    croak "$where: node_type is '$nt' (only arrays are supported)" unless $nt eq 'array';

    my $shape = $m->{shape};
    croak "$where: shape must be a list of non-negative integers" unless _is_uint_list($shape, 1);

    my $dt = $m->{data_type};
    croak "$where: data_type must be a string" unless defined $dt && !ref $dt;
    croak "$where: data_type '$dt' is not supported" unless $DTYPE{$dt};

    my $grid = $m->{chunk_grid} // {};
    my $gname = ref($grid) eq 'HASH' ? ($grid->{name} // '') : '';
    croak "$where: chunk_grid '$gname' is not supported (only 'regular')" unless $gname eq 'regular';
    my $cs = $grid->{configuration}{chunk_shape};
    croak "$where: chunk_shape must be a list of positive integers"
        unless _is_uint_list($cs, 1) && !grep { $_ == 0 } @$cs;
    croak "$where: chunk_shape has " . @$cs . " dimensions, shape has " . @$shape
        unless @$cs == @$shape;

    my $cke = $m->{chunk_key_encoding} // { name => 'default' };
    my $kname = $cke->{name} // '';
    croak "$where: chunk_key_encoding '$kname' is not supported" unless $kname eq 'default' || $kname eq 'v2';
    my $sep = $cke->{configuration}{separator} // ($kname eq 'v2' ? '.' : '/');
    croak "$where: chunk key separator '$sep' is not '/' or '.'" unless $sep eq '/' || $sep eq '.';

    my $codecs = $m->{codecs};
    croak "$where: codecs must be a non-empty list" unless ref($codecs) eq 'ARRAY' && @$codecs;
    for my $c (@$codecs) {
        croak "$where: each codec must be an object with a name" unless ref($c) eq 'HASH' && defined $c->{name};
    }
    my $st = $m->{storage_transformers} // [];
    croak "$where: storage_transformers are not supported" if ref($st) eq 'ARRAY' && @$st;

    my $dn = $m->{dimension_names};
    croak "$where: dimension_names has the wrong length"
        if defined $dn && (ref($dn) ne 'ARRAY' || @$dn != @$shape);

    my ($pt, $size, $ncomp) = @{ $DTYPE{$dt} };
    return {
        shape => [@$shape], chunk_shape => [@$cs], data_type => $dt,
        pdl_type => $pt, itemsize => $size, ncomp => $ncomp,
        key_name => $kname, separator => $sep,
        fill_value => $m->{fill_value}, codecs => $codecs,
        dimension_names => $dn, attributes => $m->{attributes} // {},
    };
}

# to_json(%a) -> the text of zarr.json. shape, chunk_shape and dimension_names are given in C order
sub to_json {
    my (%a) = @_;
    my %m = (
        zarr_format => 3,
        node_type   => 'array',
        shape       => [map { 0 + $_ } @{ $a{shape} }],
        data_type   => $a{data_type},
        chunk_grid  => { name => 'regular', configuration => { chunk_shape => [map { 0 + $_ } @{ $a{chunk_shape} }] } },
        chunk_key_encoding => { name => 'default', configuration => { separator => '/' } },
        fill_value  => encode_fill($a{data_type}, $a{fill_value}),
        codecs      => $a{codecs},
        attributes  => _chars($a{attributes} // {}),
        storage_transformers => [],
    );
    $m{dimension_names} = _chars($a{dimension_names}) if $a{dimension_names};
    return json()->encode(\%m);
}

# chunk_key($meta, @idx) -> 'c/0/3' ('default'), '0.3' ('v2'). @idx is in C order
sub chunk_key {
    my ($m, @idx) = @_;
    if ($m->{key_name} eq 'v2') {
        return @idx ? join($m->{separator}, @idx) : '0';
    }
    return join($m->{separator}, 'c', @idx);
}

my $INF = 9**9**9;
my $NAN = $INF - $INF;

sub _float_from_json {
    my ($v, $size, $where) = @_;
    return 0 + $v if !ref $v && $v =~ /^[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?$/;
    return $NAN  if $v eq 'NaN';
    return $INF  if $v eq 'Infinity';
    return -$INF if $v eq '-Infinity';
    if ($v =~ /^0x([0-9a-fA-F]+)$/) {     # a value written as its bits
        my $hex = $1;
        croak "$where: fill_value $v has the wrong number of hex digits" unless length($hex) == 2 * $size;
        return unpack('f>', pack('H*', $hex)) if $size == 4;
        return unpack('d>', pack('H*', $hex)) if $size == 8;
    }
    croak "$where: cannot read fill_value '$v'";
}

# decode_fill($meta) -> one number for real types, [re, im] for complex
sub decode_fill {
    my ($m, $where) = @_;
    $where //= 'zarr.json';
    my $v = $m->{fill_value};
    my $dt = $m->{data_type};
    croak "$where: fill_value is missing" unless defined $v;
    if ($dt eq 'bool') {
        return (ref $v ? ($v ? 1 : 0) : ($v ? 1 : 0));
    }
    if ($dt =~ /^u?int/) {
        croak "$where: fill_value '$v' is not an integer" unless !ref $v && $v =~ /^-?\d+$/;
        return $v;    # returned as a string, so that a 64-bit integer is not rounded
    }
    my $half = $m->{itemsize} / $m->{ncomp};
    if ($m->{ncomp} == 2) {
        croak "$where: fill_value of $dt must be [real, imag]" unless ref($v) eq 'ARRAY' && @$v == 2;
        return [map { _float_from_json($_, $half, $where) } @$v];
    }
    return _float_from_json($v, $half, $where);
}

sub _float_to_json {
    my ($x) = @_;
    return 'NaN' if $x != $x;
    return 'Infinity' if $x == $INF;
    return '-Infinity' if $x == -$INF;
    return 0.0 + $x;
}

# encode_fill($data_type, $value) -> the value to write in zarr.json
sub encode_fill {
    my ($dt, $v) = @_;
    $v //= 0;
    return $v ? JSON::PP::true : JSON::PP::false if $dt eq 'bool';
    if ($dt =~ /^u?int/) {
        croak "fill_value '$v' is not an integer" unless $v =~ /^-?\d+$/;
        return 0 + $v if length($v) < 16;
        return $v =~ /^-/ ? -(0 + substr($v, 1)) : 0 + $v;   # JSON::PP writes big integers as numbers
    }
    if ($dt =~ /^complex/) {
        my ($re, $im) = ref($v) eq 'ARRAY' ? @$v : ($v, 0);
        return [_float_to_json($re), _float_to_json($im)];
    }
    return _float_to_json($v);
}

1;

__END__

=head1 NAME

PDL::IO::Zarr::Meta - Zarr v3 array metadata (zarr.json) and chunk keys, without PDL

=head1 DESCRIPTION

Used by L<PDL::IO::Zarr>. Shapes are kept in Zarr (C) order here; L<PDL::IO::Zarr>
reverses them to PDL dimension order.

=cut

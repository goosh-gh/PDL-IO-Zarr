package PDL::IO::Zarr::Meta;

# Zarr v3 の配列のメタデータ(zarr.json)の読み書きと、チャンクのキーの組み立て。
# PDL に依存しない(ファイルの層)。形・チャンクの形はすべて Zarr の向き(C 順)で持つ。

use strict;
use warnings;
use Carp qw(croak);
use JSON::PP ();

our $VERSION = '0.04';

# data_type => [PDL の型の名前, 1 要素のバイト数, 成分の数(複素数は 2)]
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

# PDL の型の名前 => data_type(書き込みで使う。byte は uint8)
our %DTYPE_OF_PDL = map { $DTYPE{$_}[0] => $_ } grep { $_ ne 'bool' } keys %DTYPE;

# 非 ASCII の文字は \uXXXX で書く(zarr-python と同じ。文字コードに左右されない)
sub json { JSON::PP->new->canonical->pretty->allow_nonref->ascii }

# 文字列の値とキーを文字の列にそろえる。'use utf8' の無いスクリプトの 'µV' は UTF-8 のバイト列なので、
# 非 ASCII を含み UTF-8 として正しいバイト列は文字に直す。'use utf8' の下の 'µV'(\xB5)は UTF-8 として
# 正しくないので、そのまま文字として扱われる。数はそのまま返す(写しで調べ、数を文字列に変えない)
sub _chars {
    my ($v) = @_;
    return $v unless defined $v;
    if (ref($v) eq 'HASH')  { return { map { _chars($_) => _chars($v->{$_}) } keys %$v } }
    if (ref($v) eq 'ARRAY') { return [map { _chars($_) } @$v] }
    return $v if ref $v;
    my $c = "$v";
    return $v unless $c =~ /[^\x00-\x7f]/;
    utf8::decode($c) unless $c =~ /[^\x00-\xff]/;    # UTF-8 として正しくなければ変わらない
    return $c;
}

# zarr.json を読む JSON のデコーダ。Cpanel::JSON::XS があればそれ(開く時間が約 1/10 になる。
# 1 時間の配列の 30 秒窓を開いて読む時間のうち約 0.4 ms が JSON::PP の解析だった)、無ければ JSON::PP。
# 環境変数 PDL_IO_ZARR_JSON=pp で JSON::PP に固定する(テストで両方の経路を通すため)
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

# parse($json_text) -> 検査済みのハッシュ
#   shape, chunk_shape(C 順の配列)、data_type、pdl_type、itemsize、ncomp、
#   key_name('default' か 'v2')、separator、fill_value(zarr.json の値のまま)、
#   codecs(zarr.json の配列のまま)、dimension_names(C 順、無ければ undef)、attributes
sub parse {
    my ($text, $where) = @_;
    $where //= 'zarr.json';
    # ファイルのバイト列(UTF-8)を文字にする。0.03 までが 'use utf8' の下の 'µV' を 1 バイトで書いた、
    # UTF-8 として正しくないファイルは変わらず、そのまま読める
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

# to_json(%a) -> zarr.json の文字列。shape・chunk_shape・dimension_names は C 順で渡す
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

# chunk_key($meta, @idx) -> 'c/0/3'('default')、'0.3'('v2')。@idx は C 順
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
    if ($v =~ /^0x([0-9a-fA-F]+)$/) {     # ビット列で書いた値
        my $hex = $1;
        croak "$where: fill_value $v has the wrong number of hex digits" unless length($hex) == 2 * $size;
        return unpack('f>', pack('H*', $hex)) if $size == 4;
        return unpack('d>', pack('H*', $hex)) if $size == 8;
    }
    croak "$where: cannot read fill_value '$v'";
}

# decode_fill($meta) -> 実数は数 1 つ、複素数は [実部, 虚部]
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
        return $v;    # 64 ビットの整数を丸めないように文字列のまま返す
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

# encode_fill($data_type, $value) -> zarr.json に書く値
sub encode_fill {
    my ($dt, $v) = @_;
    $v //= 0;
    return $v ? JSON::PP::true : JSON::PP::false if $dt eq 'bool';
    if ($dt =~ /^u?int/) {
        croak "fill_value '$v' is not an integer" unless $v =~ /^-?\d+$/;
        return 0 + $v if length($v) < 16;
        return $v =~ /^-/ ? -(0 + substr($v, 1)) : 0 + $v;   # JSON::PP は大きな整数を数として書く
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

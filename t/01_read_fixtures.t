# Python の zarr(tools/make_zarr_fixtures.py)が書いた t/data/*.zarr を読み、
# 同じスクリプトが zarr で読み戻して保存した <name>.raw(C 順・リトルエンディアン)と全要素で比べる。
use strict;
use warnings;
use Test::More;
use Test::PDL qw(is_pdl);
use PDL::LiteF;
use PDL::IO::Zarr qw(rzarr);
use PDL::IO::Zarr::Codec;
use JSON::PP;
use FindBin;

my $dir = "$FindBin::Bin/data";
my $fx = decode_json(do { local (@ARGV, $/) = "$dir/fixtures.json"; <> });

# zarr の data_type → PDL の型(仕様の対応。テスト側で独立に持つ)
my %T = (bool => 'byte', int8 => 'sbyte', uint8 => 'byte', int16 => 'short', uint16 => 'ushort',
         int32 => 'long', uint32 => 'ulong', int64 => 'longlong', uint64 => 'ulonglong',
         float32 => 'float', float64 => 'double', complex64 => 'cfloat', complex128 => 'cdouble');

sub expected {
    my ($c) = @_;
    my $raw = do { local $/; open my $fh, '<:raw', "$dir/$c->{name}.raw" or die $!; <$fh> };
    my $p = zeroes(PDL::Type->new($T{ $c->{dtype} }), reverse @{ $c->{shape} });
    die "this test assumes a little-endian machine" unless pack('s', 1) eq "\x01\x00";
    ${ $p->get_dataref } = $raw;
    $p->upd_data;
    return $p;
}

my $have_zstd = PDL::IO::Zarr::Codec::have_zstd();
for my $c (@{ $fx->{cases} }) {
    my $n = $c->{name};
  SKIP: {
        skip "$n: Compress::Stream::Zstd is not installed", 3
            if !$have_zstd && grep { $_ eq 'zstd' } @{ $c->{codecs} };
        my $got = rzarr("$dir/$n.zarr");
        my $exp = expected($c);
        is_pdl($got, $exp, { atol => 0, rtol => 0, test_name => "$n: values (" . join('+', @{ $c->{codecs} }) . ")" });
        is_deeply([$got->dims], [reverse @{ $c->{shape} }], "$n: dims are the reversed shape");
        my $z = PDL::IO::Zarr->open("$dir/$n.zarr");
        is_deeply([$z->chunk_dims], [reverse @{ $c->{chunks} }], "$n: chunk dims");
    }
}

# 脳波らしい配列: dimension_names・attributes が PDL の次元の順で戻る
my $e = rzarr("$dir/eeg_like.zarr");
is_deeply($e->hdr->{zarr}{dimension_names}, ['channel', 'time'], 'dimension_names in PDL order');
is($e->hdr->{zarr}{attributes}{sampling_rate_hz}, 500, 'attributes');

# fill value: ファイルの無いチャンク
my $f = rzarr("$dir/fill_int16.zarr");
is($f->at(2, 0), -7, 'fill_int16: missing chunk reads as fill_value');
is(PDL::IO::Zarr->open("$dir/fill_c64.zarr")->fill_value->[1], -2, 'complex fill_value [re, im]');
my $fn = rzarr("$dir/fill_f32_nan.zarr");
ok($fn->isnan->at(0, 0) && !$fn->isnan->at(2, 3), 'fill_f32_nan: NaN fill where nothing was written');

done_testing;

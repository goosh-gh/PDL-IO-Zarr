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
        my @codecs = (@{ $c->{codecs} }, @{ $c->{inner_codecs} // [] });
        skip "$n: Compress::Stream::Zstd is not installed", 4
            if !$have_zstd && grep { $_ eq 'zstd' } @codecs;
        my $got = rzarr("$dir/$n.zarr");
        my $exp = expected($c);
        is_pdl($got, $exp, { atol => 0, rtol => 0, test_name => "$n: values (" . join('+', @codecs) . ")" });
        is_deeply([$got->dims], [reverse @{ $c->{shape} }], "$n: dims are the reversed shape");
        my $z = PDL::IO::Zarr->open("$dir/$n.zarr");
        is_deeply([$z->chunk_dims], [reverse @{ $c->{chunks} }], "$n: chunk dims");
        is_deeply([$z->shard_dims], [reverse @{ $c->{shards} // [] }], "$n: shard dims");
    }
}

# シャード: 内側のチャンクやシャードの境目をまたぐ窓を、全体を読んで切ったものと比べる
for my $c (grep { $_->{shards} } @{ $fx->{cases} }) {
    my $n = $c->{name};
  SKIP: {
        skip "$n: Compress::Stream::Zstd is not installed", 1
            if !$have_zstd && grep { $_ eq 'zstd' } @{ $c->{inner_codecs} };
        my $exp = expected($c);
        my @d = $exp->dims;
        # 各次元で 1 から 最後-1 まで(両端の 1 要素ずつを落とす)
        my $spec = join ',', map { $_ > 2 ? '1:' . ($_ - 2) : ':' } @d;
        is_pdl(rzarr("$dir/$n.zarr", $spec), $exp->slice($spec)->sever,
               { atol => 0, rtol => 0, test_name => "$n: window $spec" });
    }
}
{
    my $exp = expected((grep { $_->{name} eq 'shard_eeg' } @{ $fx->{cases} })[0]);
    is_pdl(rzarr("$dir/shard_eeg.zarr", ':,490:760'), $exp->slice(':,490:760')->sever,
           { atol => 0, rtol => 0, test_name => 'shard_eeg: window across a shard boundary (500)' });
    is_pdl(rzarr("$dir/shard_eeg.zarr", '(2),1000:'), $exp->slice('(2),1000:')->sever,
           { atol => 0, rtol => 0, test_name => 'shard_eeg: one channel, last partial shard' });
    is_deeply(rzarr("$dir/shard_eeg.zarr", '0,0')->hdr->{zarr}{shards}, [4, 500], 'hdr shards in PDL order');
    my $sf = rzarr("$dir/shard_fill.zarr");
    is($sf->at(5, 0), -7.5, 'shard_fill: empty inner chunk reads as fill_value');
    ok(!-e "$dir/shard_fill.zarr/c/0/1" && $sf->at(7, 0) == -7.5, 'shard_fill: missing shard file reads as fill_value');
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
my $isnan = $fn != $fn;    # PDL の isnan は 2.105 から
ok($isnan->at(0, 0) && !$isnan->at(2, 3), 'fill_f32_nan: NaN fill where nothing was written');

done_testing;

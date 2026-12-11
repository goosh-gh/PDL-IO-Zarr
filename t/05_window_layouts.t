# 窓の読み込みを、チャンクの並びとコーデックの組み合わせごとに、全体を slice したものと比べる。
# 最後の次元以外がちょうど 1 チャンク分の窓(全チャンネル × 時間窓の形)は、ndarray を作らずに
# バイト列のまま写す経路を通る。その経路を通る窓・通らない窓(位置がチャンクの境目からずれる、
# 2 チャンクにまたがる)を、ビッグエンディアン・転置・シャード・圧縮と組み合わせて読む。
use strict;
use warnings;
use Test::More;
use Test::PDL qw(is_pdl);
use PDL::LiteF;
use PDL::IO::Zarr qw(rzarr wzarr);
use PDL::IO::Zarr::Codec;
use File::Temp qw(tempdir);

my $tmp = tempdir(CLEANUP => 1);
sub same { is_pdl($_[0], $_[1], { atol => 0, rtol => 0, test_name => $_[2] }) }
my $n = 0;

# 型ごとに、要素がすべて違う値の配列
sub sample {
    my ($t, @dims) = @_;
    my $k = sequence(double, @dims);
    my $type = PDL::Type->new($t);
    return PDL::czip($k * 0.5 - 7, -$k)->convert($type->enum) if $t =~ /^c/;
    return (($k % 251) - ($t =~ /^(byte|ushort)$/ ? 0 : 100))->convert($type->enum);
}

# (6, 25): チャンク (3, 10)。dim 0 の '0:2'・'3:5' はちょうど 1 チャンク分(バイト列のまま写す)、
# '1:3' は大きさが 1 チャンク分でも境目からずれる、'2:4'・':' は 2 チャンクにまたがる
my @win2 = (':,:', '0:2,:', '3:5,7:21', '0:2,(12)', '1:3,0:24', '1:3,5:14', '2:4,3:23', ':,19:20', '(4),:');
# (6, 4, 25): チャンク (6, 2, 10)。dim 0 は全体で 1 チャンク、dim 1 の '0:1'・'2:3' がちょうど 1 チャンク分
my @win3 = (':,:,:', ':,0:1,4:18', ':,2:3,:', ':,1:2,4:18', ':,(2),:', '2:4,0:1,0:9', ':,:,(24)');

my @layouts = (
    [ 'little',        {} ],
    [ 'big',           { endian => 'big' } ],
    [ 'transpose',     { transpose => 'T' } ],
    [ 'gzip',          { compressor => 'gzip' } ],
    [ 'shards',        { shards => 'S' } ],
    [ 'shards big',    { shards => 'S', endian => 'big' } ],
    [ 'shards transpose gzip', { shards => 'S', transpose => 'T', compressor => 'gzip' } ],
);

for my $t (qw(short double byte cdouble)) {
    for my $case ([ [6, 25], [3, 10], [6, 20], [1, 0], \@win2 ],
                  [ [6, 4, 25], [6, 2, 10], [6, 4, 20], [2, 0, 1], \@win3 ]) {
        my ($dims, $chunks, $shards, $order, $wins) = @$case;
        my $x = sample($t, @$dims);
        for my $l (@layouts) {
            my ($name, $o) = @$l;
            my %opt = (chunks => $chunks, compressor => 'none', %$o);
            $opt{shards}    = $shards if ($opt{shards} // '') eq 'S';
            $opt{transpose} = $order  if ($opt{transpose} // '') eq 'T';
            my $p = "$tmp/a" . $n++ . '.zarr';
            wzarr($x, $p, %opt);
            for my $w (@$wins) {
                same(rzarr($p, $w), $x->slice($w)->sever, "$t (@$dims) $name '$w'");
            }
        }
    }
}

# fill_value の部分(ファイルの無いチャンク)と、バイト列のまま写す経路が混ざる窓
{
    my $x = sample('short', 6, 30);
    $x->slice(':,10:19') .= 5;
    my $p = "$tmp/fill.zarr";
    wzarr($x, $p, chunks => [6, 10], compressor => 'none', fill_value => 5, skip_fill_chunks => 1);
    ok(!-e "$p/c/1/0", 'the chunk of fill values has no file');
    same(rzarr($p, ':,4:27'), $x->slice(':,4:27')->sever, 'window across a missing chunk');
}

done_testing;

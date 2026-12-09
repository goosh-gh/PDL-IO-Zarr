# 範囲を指定した読み出し: チャンクの境界をまたぐ範囲・端の欠けたチャンク・dim を落とす '(a)'・負の添字を、
# 全体を読んでから slice したものと比べる。範囲の外は die する。
use strict;
use warnings;
use Test::More;
use Test::PDL qw(is_pdl);
use Test::Exception;
use PDL::LiteF;
use PDL::IO::Zarr qw(rzarr);
use FindBin;

my $dir = "$FindBin::Bin/data";
sub same { is_pdl($_[0], $_[1], { atol => 0, rtol => 0, test_name => $_[2] }) }

# eeg_like: PDL の (4, 1003)、チャンク (4, 250)。最後のチャンクは 3 サンプル
my $p = "$dir/eeg_like.zarr";
my $all = rzarr($p);
for my $r (':,0:249', ':,249:250', ':,240:760', ':,1000:1002', ':,999:', ':,:5', '1:2,300:301',
           '2,500', ':,-3:-1', '(1),100:600', ':,(1002)', '(0),(0)', '3') {
    (my $want = $r) =~ s/^3$/3,:/;
    same(rzarr($p, $r), $all->slice($want)->sever, "eeg_like [$r]");
}
same(rzarr($p, [undef, [250, 499]]), $all->slice(':,250:499')->sever, 'array-ref range');

# 3 次元・転置つき: すべての開始・終了の組を dim 1 で試し、ほかの次元も境界をまたぐ
my $q = "$dir/nd3_transpose.zarr";
my $a3 = rzarr($q);
my $ok = 1;
for my $lo (0 .. 4) {
    for my $hi ($lo .. 4) {
        my $r = "1:4,$lo:$hi,0:2";
        my $g = rzarr($q, $r);
        $ok &&= ($g->dims == 3) && (($g - $a3->slice($r))->abs->max->sclr == 0);
    }
}
ok($ok, 'nd3_transpose: every [lo, hi] on dim 1 matches the full read');

# fill の入った配列の一部
my $f = rzarr("$dir/fill_int16.zarr");
same(rzarr("$dir/fill_int16.zarr", '1:3,2:5'), $f->slice('1:3,2:5')->sever, 'window over missing chunks');

throws_ok { rzarr($p, ':,0:1003') } qr/outside dim 1/, 'range past the end dies';
throws_ok { rzarr($p, ':,0:10:2') } qr/steps are not supported/, 'steps are refused';
throws_ok { rzarr($p, '0,0,0') } qr/too many dimensions/, 'too many dims';

done_testing;

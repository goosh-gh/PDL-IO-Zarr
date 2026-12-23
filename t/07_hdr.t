# ndarray のヘッダ(hdr)と zarr.json の attributes の行き来。FITS のキーと単位が PDL::Transform の t_fits で
# そのまま使えること、rfits のヘッダ、attributes との優先順位、JSON にできない値、範囲の読み込みを確かめる。
use strict;
use warnings;
use Test::More;
use Test::PDL qw(is_pdl);
use Test::Exception;
use PDL::LiteF;
use PDL::IO::FITS;
use PDL::Transform;
use PDL::IO::Zarr qw(rzarr wzarr);
use File::Temp qw(tempdir);
use JSON::PP;

my $tmp = tempdir(CLEANUP => 1);
my @warn;
local $SIG{__WARN__} = sub { push @warn, @_ };
sub attrs { decode_json(do { local (@ARGV, $/) = "$_[0]/zarr.json"; <> })->{attributes} }
sub nozarr { my %h = %{ $_[0]->gethdr // {} }; delete $h{zarr}; \%h }

# dim 0 = チャンネル(5 mm 間隔)、dim 1 = 時間(2 ms 間隔、10 s から)
my %fits = (NAXIS => 2, NAXIS1 => 6, NAXIS2 => 50, CRPIX1 => 1, CRPIX2 => 1, CRVAL1 => 0, CRVAL2 => 10,
            CDELT1 => 5, CDELT2 => 0.002, CTYPE1 => 'POSITION', CTYPE2 => 'TIME', CUNIT1 => 'mm', CUNIT2 => 's',
            BUNIT => 'uV', OBJECT => '0012');
my $x = sequence(float, 6, 50);
$x->sethdr({ %fits });

# 書いて読むと同じヘッダ。t_fits がそのまま使え、単位も渡る
{
    my $p = "$tmp/fits.zarr";
    wzarr($x, $p, chunks => [6, 20], compressor => 'none');
    is_deeply(attrs($p), \%fits, 'hdr is written as flat attributes');
    my $r = rzarr($p);
    is_deeply(nozarr($r), \%fits, 'attributes are the hdr');
    is_deeply($r->hdr->{zarr}{attributes}, \%fits, 'hdr->{zarr}{attributes} as before');
    is_deeply($x->hdr, \%fits, 'the hdr of the written ndarray is unchanged');
    my $t = t_fits($r);
    is_pdl($t->apply(pdl(3, 25)), pdl(15, 10.05), 't_fits: pixel (3, 25) is 15 mm, 10.05 s');
    is_deeply([@{ $t->{ounit} }], ['mm', 's'], 't_fits: units of the axes');

    # 読んだものを書き直しても残り、hdr->{zarr} は書かれない
    $r->hdr->{units} = 'uV';
    wzarr($r, "$tmp/again.zarr", compressor => 'none');
    is_deeply(attrs("$tmp/again.zarr"), { %fits, units => 'uV' }, 'rzarr -> edit hdr -> wzarr');

    # 範囲: ヘッダは配列全体のもの。CRPIX2 を範囲の始まりだけずらすと正しい時刻になる(POD の説明)
    my $w = rzarr($p, ':,20:39');
    is($w->hdr->{CRPIX2}, 1, 'range: hdr is that of the whole array');
    $w->hdr->{CRPIX2} -= 20;
    is_pdl(t_fits($w)->apply(pdl(0, 0)), pdl(0, 10.04), 'range: shifted CRPIX2 gives the time of the first sample');
    is($w->hdr->{zarr}{attributes}{CRPIX2}, 1, 'editing hdr leaves hdr->{zarr}{attributes}');
}

# attributes と hdr => 0
{
    my $p = "$tmp/attr.zarr";
    wzarr($x, $p, compressor => 'none', attributes => { BUNIT => 'mV', fs => 500 });
    is_deeply(attrs($p), { %fits, BUNIT => 'mV', fs => 500 }, 'attributes are added, and win over hdr');
    wzarr($x, $p, compressor => 'none', overwrite => 1, hdr => 0);
    is_deeply(attrs($p), {}, 'hdr => 0');
    wzarr($x, $p, compressor => 'none', overwrite => 1, hdr => 0, attributes => { fs => 500 });
    is_deeply(attrs($p), { fs => 500 }, 'hdr => 0 with attributes');
    my $y = sequence(3);
    wzarr($y, "$tmp/nohdr.zarr", compressor => 'none');
    is_deeply(attrs("$tmp/nohdr.zarr"), {}, 'no hdr');
    is($y->gethdr, undef, 'writing does not create a hdr');
    is_deeply([keys %{ rzarr("$tmp/nohdr.zarr")->hdr }], ['zarr'], 'no attributes: only hdr->{zarr}');
}
is_deeply(\@warn, [], 'no warnings so far');

# rfits のヘッダ(Astro::FITS::Header があればタイドハッシュ、無ければ普通のハッシュ)
for my $afh (0, 1) {
  SKIP: {
        skip 'Astro::FITS::Header is not installed', 3 if $afh && !eval { require Astro::FITS::Header; 1 };
        my $h = $x->copy;
        $h->sethdr({ %fits, HISTORY => "one\ntwo" });
        wfits($h, "$tmp/a.fits");
        my $f = rfits("$tmp/a.fits", { afh => $afh });
        is(ref(tied %{ $f->hdr }) || '', $afh ? 'Astro::FITS::Header' : '', "afh=$afh: kind of header");
        wzarr($f, "$tmp/f$afh.zarr", compressor => 'none');
        my $r = rzarr("$tmp/f$afh.zarr");
        is_deeply(nozarr($r), { map { $_ => $f->hdr->{$_} } keys %{ $f->hdr } }, "afh=$afh: every keyword read back");
        is_pdl(t_fits($r)->apply(pdl(3, 25)), pdl(15, 10.05), "afh=$afh: FITS -> Zarr -> t_fits");
    }
}

# JSON にできる値とできない値
{
    my $p = "$tmp/values.zarr";
    my $inf = 9**9**9;
    my %good = (list => [1, 'a', [2.5]], hash => { a => { b => undef } }, undef => undef, nan_text => 'NaN', empty => '');
    my %bad = (nd => pdl(1, 2), code => sub { 1 }, nan => $inf / $inf, inf => -$inf, deep => [{ a => pdl(1) }]);
    my $y = sequence(3);
    $y->sethdr({ %good, %bad, yes => JSON::PP::true });
    @warn = ();
    wzarr($y, $p, compressor => 'none');
    is_deeply([map { /hdr key '(\w+)' is left out/ ? $1 : $_ } @warn], [sort keys %bad], 'one warning for each key left out');
    my $a = attrs($p);
    ok(JSON::PP::is_bool($a->{yes}) && $a->{yes}, 'boolean');
    delete $a->{yes};
    is_deeply($a, \%good, 'the other keys are written');
    is_pdl(rzarr($p), do { my $z = sequence(3); $z }, 'the data are written');
    for my $k (sort keys %bad) {
        throws_ok { wzarr(sequence(3), $p, overwrite => 1, attributes => { $k => $bad{$k} }) }
            qr/attribute '$k' cannot be stored/, "attributes: $k is an error";
    }
    throws_ok { wzarr(sequence(3), $p, overwrite => 1, attributes => [1]) } qr/must be a hash ref/, 'attributes not a hash';
    is_deeply(attrs($p)->{list}, $good{list}, 'the array is still there after the errors');
}

done_testing;

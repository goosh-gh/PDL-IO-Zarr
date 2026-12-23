# 個人の情報(名前・生年月日・患者番号・ファイルの場所)が既定で zarr.json に残らないこと、keep_private で
# 種類ごとに残せること、FITS のヘッダと研究用の番号はそのままなこと。名前・番号はすべて架空のもの。
use strict;
use warnings;
use utf8;
use Test::More;
use Test::Exception;
use PDL::LiteF;
use PDL::IO::Zarr qw(wzarr);
use File::Temp qw(tempdir);
use JSON::PP;
use Encode ();

my $tmp = tempdir(CLEANUP => 1);
my ($N, $M) = ('#### ####', '####');
my (@warn, $n);
local $SIG{__WARN__} = sub { push @warn, @_ };
sub u { Encode::encode('UTF-8', $_[0]) }

# ヘッダ $hdr・オプション %o で書き、書かれた attributes を返す
sub written {
    my ($hdr, %o) = @_;
    my $x = sequence(3);
    $x->sethdr($hdr) if $hdr;
    my $p = "$tmp/a" . $n++ . '.zarr';
    @warn = ();
    wzarr($x, $p, compressor => 'none', %o);
    return decode_json(do { local (@ARGV, $/) = "$p/zarr.json"; <> })->{attributes};
}
sub attr_as { my ($k, $v, %o) = @_; written(undef, attributes => { $k => $v }, %o)->{$k} }

# PDL::IO::BIDS が付けるヘッダの形(最上位と _bids の両方に同じキーが入る)
my %json = (PatientName => 'Test^Hanako', PatientID => '0012345', PatientBirthDate => '1951-05-02',
            Modality => 'MR', EchoTime => 0.03, SeriesDescription => 'T1');
my %masked = (%json, PatientName => $N, PatientID => $M, PatientBirthDate => $M);
my %files = (_bids_file => '/Users/hanako/sub-01/T1w.nii', _bids_json => '/Users/hanako/sub-01/T1w.json',
             _bids_basename => 'Test_Hanako.nii');
my %rest = (_nifti_header => { pixdim => [1, 2, 3] }, dim => [3, 2, 2]);
my $hdr = { %json, %files, %rest, _bids => { %json } };
is_deeply(written($hdr), { %masked, %rest, _bids => { %masked } }, 'BIDS header');
is_deeply($hdr, { %json, %files, %rest, _bids => { %json } }, 'the hdr in memory is not changed');
is(scalar(@warn), 9, 'one warning for each value');
ok(!(grep { /Hanako|hanako|12345|1951/ } @warn), 'the warnings do not show the values');

# keep_private
is_deeply(written($hdr, keep_private => 1), $hdr, 'keep_private => 1 keeps everything');
is_deeply(\@warn, [], 'without warnings');
is_deeply(written($hdr, keep_private => [qw(name birthdate id path)]), $hdr, 'the four kinds are everything');
for (['name', 'PatientName'], ['birthdate', 'PatientBirthDate'], ['id', 'PatientID']) {
    my ($kind, $key) = @$_;
    is_deeply(written($hdr, keep_private => [$kind]),
              { %masked, $key => $json{$key}, %rest, _bids => { %masked, $key => $json{$key} } }, "keep_private => ['$kind']");
}
is_deeply(written($hdr, keep_private => ['path']), { %masked, %files, %rest, _bids => { %masked } }, "keep_private => ['path']");
is_deeply(written($hdr, keep_private => []), written($hdr), 'an empty list keeps nothing');
throws_ok { written($hdr, keep_private => ['names']) } qr/'names' is not one of/, 'an unknown kind is an error';
throws_ok { written($hdr, keep_private => 'id') } qr/must be 0, 1 or an array ref/, 'a string is an error, not "keep all"';

# キーの書き方
is(attr_as($_ => 'Test Hanako'), $N, 'name: ' . u($_))
    for qw(PatientName patient_name PATIENT-NAME subject_name SubjectName participant_name first_name last_name
           PatientBirthName OtherPatientNames 00100010 氏名 患者名 被験者名), 'Patient Name';
is(attr_as($_ => '1951-05-02'), $M, 'birthdate: ' . u($_))
    for qw(PatientBirthDate birthdate birth_date date_of_birth DOB birthday SubjectBirthDate 00100030 生年月日);
is(attr_as($_ => 'A-1'), $M, 'id: ' . u($_)) for qw(PatientID patient_id patient_number MRN hospital_id 00100020 患者番号 カルテ番号);
is(attr_as(PatientID => 1234567), $M, 'id as a number');
{ no utf8; my $b = written(undef, attributes => { '氏名' => '試験 花子' }); is_deeply([values %$b], [$N], 'key as UTF-8 bytes') }
is_deeply(attr_as(subject_info => { name => 'Hanako', birthday => [1951, 5, 2], id => 3 }),
          { name => $N, birthday => [$M, $M, $M], id => 3 }, 'subject_info');
is_deeply(attr_as(PatientName => { Alphabetic => 'Test^Hanako' }), { Alphabetic => $N }, 'name as a hash');
is(scalar(@warn), 1, 'warned for a hash');
is_deeply(attr_as(runs => [{ PatientName => 'A B', file => 'x.nii' }]), [{ PatientName => $N }], 'inside an array');

# 研究用の番号は残し、患者番号に見えるもの(5 桁以上)は伏せる
is(attr_as(@$_[0, 1]), $_->[2], "$_->[0] '$_->[1]'")
    for [subject_id => 'S01', 'S01'], [participant_id => 'sub-012', 'sub-012'], [subject_id => '0012345', $M],
        [subject => 'S01', 'S01'], [subject => 'sub-012', 'sub-012'], [subject => 'MCH-0234567', $M],
        [patient => 'S01', $M], [subject => 12, 12], [subject => 1234567, $M], [subject => 'X', 'X'], [subject => '', ''],
        [subject => 'Test Hanako', $N], [subject => 'Hanako', $N];
is(attr_as(subject => '試験花子'), $N, 'a Japanese name in subject');

# EDF+ の欄 'code sex birthdate name'
my $edf = 'MCH-0234567 F 02-MAY-1951 Test_Hanako';
is(attr_as(subject => $edf), "$M F $M $N", 'EDF+ subject');
is(attr_as(subject => "$M F $M $N"), "$M F $M $N", 'EDF+ subject, masked before');
is_deeply(\@warn, [], 'does not warn again');
is(attr_as(subject => 'S01 M X Test_Taro more'), "S01 M X $N more", 'EDF+ subject with a study code');
is(attr_as(subject => 'S01 X X X'), 'S01 X X X', 'EDF+ subject, anonymous');
is(attr_as(subject => $edf, keep_private => ['id']), "MCH-0234567 F $M $N", "EDF+ keep ['id']");
is(attr_as(subject => $edf, keep_private => ['birthdate']), "$M F 02-MAY-1951 $N", "EDF+ keep ['birthdate']");
is(attr_as(subject => $edf, keep_private => ['name']), "$M F $M Test_Hanako", "EDF+ keep ['name']");

# ファイルの場所: キーごと書かない
is_deeply(written(undef, attributes => { $_->[0] => $_->[1] }), {}, "path: $_->[0]")
    for [SourceFile => 'hanako.edf'], [filename => 'a.edf'], [source_files => ['a.edf', 'b.edf']], [path => 'x/y'],
        [source => '/Users/hanako/a.edf'], [note => 'converted from ~/data/a.edf'], [cmd => 'conv -i=/data/hanako/a.nii'],
        [origin => 'C:\\data\\a.edf'], [url => 'file:///data/a'], [list => ['ok', '/data/hanako/a']];
my %keep = (name => 'night1', channel_names => ['Fz', 'Cz'], DeviceName => 'x', units => 'uV/mm', profile => 'T1',
            url => 'https://example.org/a/b', ratio => 'EMG / EEG', date => '2026/12/23', reference => 'A1/A2',
            generator => 'tools/make.pl', path => '', file => undef,
            PatientName => 'Anonymous', subject_name => $N, first_name => '', last_name => undef, PatientID => 'X',
            PatientSex => 'F', PatientAge => '070Y');
is_deeply(written({ %keep }), \%keep, 'other keys, empty and anonymous values are kept');
is_deeply(\@warn, [], 'without warnings');

# FITS のヘッダはそのまま。attributes で渡したものは伏せる
my %fits = (SIMPLE => 'T', NAXIS => 1, OBSERVER => 'E. Hubble', SUBJECT => 'Andromeda galaxy', FILENAME => '/data/m31/a.fits');
is_deeply(written({ %fits }), \%fits, 'FITS header as it is');
is_deeply(written({ %fits }, attributes => { PatientName => 'Test Hanako' }), { %fits, PatientName => $N }, 'FITS with attributes');
is_deeply(written({ NAXIS => 1, PatientName => 'Test Hanako' }), { NAXIS => 1, PatientName => $N },
          'FITS-like keywords alone do not switch masking off');

done_testing;

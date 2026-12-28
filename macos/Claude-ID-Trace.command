#!/bin/bash
# bash ~/Downloads/Claude-ID-Trace.command
# Локальная сводка. Не подключается к сети, не создаёт файлов. Только фиксированные
# названия категорий, числа и статусы. Не выводит строки логов или значения ID.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
[[ $(uname -s) == Darwin ]] || { echo 'Требуется macOS.'; exit 1; }
[[ $EUID -ne 0 ]] || { echo 'Не используй sudo.'; exit 1; }
exec /usr/bin/perl - <<'PERL'
use strict;
use warnings;
use Fcntl qw(:DEFAULT SEEK_END);
use JSON::PP;
my $home = $ENV{HOME};
my $base = "$home/Library/Application Support/Claude";
my $dir = "$home/Library/Logs/Claude";
my $code = "$home/.claude";
sub ordinary {
    my ($path) = @_;
    my $copy = $path;
    while ($copy =~ s{/[^/]+$}{}) {
        return 0 if -l $copy;
    }
    return !-l $path && -f $path && -O $path && (stat($path))[3] == 1;
}
sub portion {
    my ($path,$limit,$tail) = @_;
    return undef unless ordinary($path);
    sysopen my $fh,$path,O_RDONLY|O_NOFOLLOW or return undef;
    return undef unless -f $fh && -O $fh;
    if (-s $fh > $limit) {
        return undef unless $tail;
        seek($fh,-$limit,SEEK_END) or return undef;
    }
    my $s = '';
    my $n = read $fh,$s,$limit;
    return defined($n) ? $s : undef;
}
sub parse_ids {
    my ($raw) = @_;
    my $root = eval { JSON::PP->new->utf8->decode($raw) };
    return {} unless ref($root) eq 'HASH';
    my %values;
    for my $block ($root, map { $root->{$_} } qw(preferences settings telemetry analytics device system)) {
        next unless ref($block) eq 'HASH';
        for my $key (keys %$block) {
            next unless $key =~ /\A(machine|user)[_-]?id\z/i;
            push @{$values{lc $1}}, $block->{$key};
        }
    }
    my %result;
    for my $field (keys %values) {
        my $items = $values{$field};
        my $id = $items->[0];
        $result{$field} = $id if @$items == 1 && defined($id) && !ref($id) && length($id) >= 16;
    }
    return \%result;
}
sub format_id {
    my ($id) = @_;
    return 'недоступен или неоднозначен' unless defined $id;
    return '64 hex' if $id =~ /\A[0-9a-f]{64}\z/i;
    return '32 hex' if $id =~ /\A[0-9a-f]{32}\z/i;
    return 'UUID' if $id =~ /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i;
    return 'другой';
}
my $ids = parse_ids(portion("$home/.claude.json", 4194304, 0) // '');
die "Не удалось прочитать ID из .claude.json.\n" unless keys %$ids;
print "--- Claude ID Trace ---\n";
for my $key (qw(machine user)) {
    print $key,"Id — ",format_id($ids->{$key}),"\n";
}
if (keys(%$ids) == 2) {
    print "Точное совпадение двух ID — ",($ids->{machine} eq $ids->{user} ? 'да' : 'нет'),"\n";
}
print "Категория | совпал machineId | совпал userId | прочитано | подходит\n";
sub scan {
    my ($label, $folder, $pattern, $backup) = @_;
    if (-l $folder || !-d $folder) { print "$label | каталог недоступен\n"; return }
    opendir(my $dh, $folder) or do { print "$label | нет доступа\n"; return };
    my @files = map { "$folder/$_" } grep { /$pattern/ && ordinary("$folder/$_") } readdir $dh;
    closedir $dh;
    my ($read,%hits);
    $read = 0;
    for my $path (sort { (-M $a // 99999) <=> (-M $b // 99999) } @files) {
        last if $read >= 24;
        my $buf = $backup ? portion($path,4194304,0) : portion($path,1048576,1);
        next unless defined $buf;
        $read++;
        my $old = parse_ids($buf) if $backup;
        for my $key (keys %$ids) {
            if ($backup) {
                $hits{$key}++ if defined($old->{$key}) && $old->{$key} eq $ids->{$key};
            } else {
                $hits{$key}++ if index($buf,$ids->{$key}) >= 0;
            }
        }
    }
    my @counts = map { exists($ids->{$_}) ? ($hits{$_} // 0) : '-' } qw(machine user);
    print join(' | ', $label, @counts, $read, scalar(@files)),"\n";
}
scan('Копии Claude Code', "$code/backups", qr/\A[.]claude[.]json[.]backup[.0-9-]*\z/, 1);
scan('Настройки Desktop', $base, qr/\A(?:config[.]json|Preferences|Local State)\z/, 0);
scan('Журналы Desktop', $dir, qr/[.]log(?:[.]\d+)?\z/i, 0);
scan('Диагностика Code', "$code/debug", qr/[.](?:txt|log)\z/i, 0);
scan('Телеметрия Code', "$code/telemetry", qr/[.](?:jsonl?|log)\z/i, 0);
print "До 24 файлов на категорию. Копии целиком до 4 МиБ, остальные до 1 МиБ с конца.\n";
print "Совпадение в файле не доказывает отправку. Формат не раскрывает источник ID.\n--- Конец ---\n";
PERL

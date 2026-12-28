#!/bin/bash
# bash ~/Downloads/Claude-Audit.command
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
my $app = -d '/Applications/Claude.app' ? '/Applications/Claude.app' : "$home/Applications/Claude.app";
my $skip = 0;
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
my @marks = (
    ['ID устройства',qr/\b(?:device[_-]?id|device[_-]?uuid|machine[_-]?id|hardware[_-]?uuid)\b/i],
    ['ID установки',qr/\b(?:install(?:ation)?[_-]?id|anonymous[_-]?id|distinct[_-]?id|client[_-]?uuid)\b/i],
    ['ID пользователя, аккаунта или организации',qr/\b(?:user|account|organization)[_-]?(?:id|uuid)\b/i],
    ['ID сеанса',qr/\bsession[_-]?(?:id|uuid)\b/i],
    ['Модель / ОС / архитектура',qr/\b(?:hardwareModel|modelIdentifier|osVersion|os_version|darwin|arm64|x86_64|cpuModel)\b/i],
    ['Язык / часовой пояс',qr/\b(?:locale|time[_-]?zone|preferredLanguages)\b/i],
    ['Сетевые поля',qr/\b(?:ip[_-]?address|client[_-]?ip|public[_-]?ip|remote[_-]?addr)\b/i],
    ['Телеметрия',qr/\b(?:telemetry|analytics|metrics|opentelemetry|otel)\b/i],
    ['Datadog',qr/\b(?:datadog|datadoghq|ddtrace)\b/i],
    ['Datadog US5 logs',qr/\bhttp-intake\.logs\.us5\.datadoghq\.com\b/i],
    ['Datadog US5 browser',qr/\bbrowser-intake-us5-datadoghq\.com\b/i],
    ['Sentry',qr/\bsentry\b/i], ['Statsig',qr/\bstatsig\b/i],
    ['Отчёты о сбоях',qr/\b(?:crashpad|crashReporter|crashReport|errorReporting)\b/i],
    ['Проверка устройства',qr/\b(?:device[_-]?check|umber[_-]?finch)\b/i],
    ['MCP',qr/\b(?:mcp|mcpServers|mcp-proxy)\b/i],
    ['Spotify',qr/\bspotify\b/i],
);
my (%logs,%cfg);
print "--- Claude Audit ---\n";
print "Ищем упоминания, сами значения не выводятся.\n";
my ($num,$bytes)=(0,0);
if (!-l $dir && -d $dir && opendir(my $dh,$dir)) {
    my @files = grep { /\A[A-Za-z0-9._ -]+[.]log(?:[.]\d+)?\z/i && ordinary("$dir/$_") } readdir $dh;
    closedir $dh;
    @files = sort { (-M "$dir/$a" // 99999) <=> (-M "$dir/$b" // 99999) } @files;
    for my $name (@files) {
        last if $num >= 24 || $bytes >= 24*1024*1024;
        my $buf = portion("$dir/$name",1024*1024,1);
        unless (defined $buf) { $skip++; next }
        $bytes += length $buf;
        $num++;
        for my $pair (@marks) { $logs{$pair->[0]}++ if $buf =~ $pair->[1] }
    }
    print "Журналы — проверено $num из ",scalar(@files)," подходящих файлов, до 1 МиБ с конца каждого.\n";
} else { print "Каталог логов недоступен.\n" }
my $configs=0;
for my $file ("$base/config.json","$base/Preferences","$base/Local State","$home/.claude.json","$code/settings.json") {
    next unless -e $file;
    my $raw=portion($file,4*1024*1024,0);
    unless (defined $raw) { $skip++; next }
    my $data=eval { JSON::PP->new->utf8->decode($raw) };
    unless (ref $data eq 'HASH') { $skip++; next }
    # Ищем только названия полей. В содержимое диалогов и наборы переменных не заходим.
    my @keys = keys %$data;
    for my $k (qw(preferences settings telemetry analytics device system)) {
        push @keys,keys %{$data->{$k}} if ref($data->{$k}) eq 'HASH';
    }
    my $list = join("\n",@keys);
    for my $pair (@marks) { $cfg{$pair->[0]}++ if $list =~ $pair->[1] }
    $configs++;
    if ($file eq "$code/settings.json") {
        my $env=ref($data->{env}) eq 'HASH' ? $data->{env} : {};
        for my $k (qw(DISABLE_TELEMETRY DISABLE_ERROR_REPORTING)) {
            my $status = !exists($env->{$k}) ? 'не задан' : defined($env->{$k}) && !ref($env->{$k}) && $env->{$k} eq '1' ? '1' : 'иное';
            print "$k — $status\n";
        }
    }
}
print "Настройки — прочитано файлов $configs. Пропущено при чтении — $skip.\n";
print "Категория | файлов настроек с полем | журналов с упоминанием\n";
for my $pair (@marks) {
    my $key=$pair->[0];
    print "$key | ",($cfg{$key}//0)," | ",($logs{$key}//0),"\n";
}
print "Каталоги (только наличие)\n";
for my $p (['Хранилище браузера',"$base/Local Storage"],['IndexedDB',"$base/IndexedDB"],
           ['Crashpad',"$base/Crashpad"],['Проекты Claude Code',"$code/projects"],
           ['Диагностика Claude Code',"$code/debug"],['Телеметрия Claude Code',"$code/telemetry"]) {
    print $p->[0]," — ",(-d $p->[1] && !-l $p->[1] ? 'есть' : 'не обнаружен'),"\n";
}
my $plist="$app/Contents/Info.plist";
if (-f $plist && -x '/usr/bin/plutil') {
    my @declared;
    for my $name (qw(Camera Microphone AppleEvents BluetoothAlways Contacts LocationWhenInUse
                     ScreenCapture LocalNetwork DocumentsFolder DesktopFolder DownloadsFolder SystemAdministration)) {
        my $pid=fork();
        next unless defined $pid;
        if (!$pid) {
            open STDOUT,'>','/dev/null' or exit 1;
            open STDERR,'>','/dev/null' or exit 1;
            exec '/usr/bin/plutil','-extract',"NS".$name."UsageDescription",'raw','-o','-',$plist;
            exit 1;
        }
        waitpid($pid,0);
        push @declared,$name if $?==0;
    }
    print "Описания запросов доступа в Info.plist — ",(join(', ',@declared)||'не найдены'),"\n";
}
print "Фактические разрешения проверь в настройках macOS → Конфиденциальность и безопасность.\n";
print "Упоминание в файле не доказывает сбор или передачу. Отсутствие совпадений не исключает их.\n";
print "--- Конец ---\n";
PERL

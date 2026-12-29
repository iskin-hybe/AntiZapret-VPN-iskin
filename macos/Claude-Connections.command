#!/bin/bash
# bash ~/Downloads/Claude-Connections.command
# Только чтение, без DNS и подключения к сервисам. Адреса и PID не выводятся.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
[[ $(uname -s) == Darwin ]] || { echo 'Требуется macOS.'; exit 1; }
[[ $EUID -ne 0 && $# == 0 ]] || { echo 'Запусти без sudo и параметров.'; exit 1; }
for cmd in /usr/bin/perl /bin/ps /usr/sbin/lsof /sbin/route /sbin/ifconfig; do
    [[ -x "$cmd" ]] || { echo "Не найден $cmd"; exit 1; }
done
exec /usr/bin/perl - "$@" <<'PERL'
use strict;
use warnings;
use Socket qw(AF_INET AF_INET6 inet_pton inet_ntop);
use Time::HiRes qw(time sleep);
$| = 1;
my $duration = 75;
my $start = time;
my (%names, %parents, %ifaces, %labels, %peers, %rows);
my $last_map = 0;
my ($stop, $samples, $with_app, $with_sockets, $errors, $udp, $unknown) = (0) x 7;
my (%groups, %routes, %processes, %udp_sockets);
$SIG{INT} = sub { $stop = 1 };

# Без аргументов процессов. В отчёт идут только обозначения групп.
sub apps {
    my (%proc, %parent, %omit);
    %names = (); %parents = ();
    open my $ps, '-|', '/bin/ps', '-axww', '-o', 'pid=,ppid=,comm=' or die "Ошибка ps\n";
    while (<$ps>) {
        next unless /^\s*(\d+)\s+(\d+)\s+(.+?)\s*$/;
        my ($pid,$ppid,$name) = ($1,$2,$3);
        $parent{$pid} = $ppid;
        my ($base) = $name =~ m{([^/]+)$};
        $base //= 'unknown';
        $base =~ s/[^a-zA-Z0-9._+() -]/_/g;
        $names{$pid} = substr($base,0,60);
        $parents{$pid} = $ppid;
        if ($name =~ m{(?:^|/)Claude[.]app/Contents/} || $name =~ /^Claude(?: Helper.*)?$/) {
            $proc{$pid} = $name =~ m{(?:^|/)Claude$} ? 'Claude' : 'Helper';
        }
        $omit{$pid} = 1 if $name =~ m{(?:^|/)(?:Brave Browser|Safari|Google Chrome|Firefox|Microsoft Edge|Arc)(?:[. ]|$)}i;
    }
    close $ps or $errors++;
    for my $pid (keys %parent) {
        next if $proc{$pid} || $omit{$pid};
        my $n = $pid;
        for (1..32) {
            $n = $parent{$n} or last;
            last if $omit{$n};
            if ($proc{$n}) { $proc{$pid} = 'Child'; last }
        }
    }
    return %proc;
}
sub normalize {
    my ($addr) = @_;
    $addr =~ s/%[a-zA-Z0-9._-]+$//;
    return unless $addr =~ /^[0-9a-fA-F:.]+$/;
    my $af = index($addr, ':') >= 0 ? AF_INET6 : AF_INET;
    my $bin = inet_pton($af,$addr) or return;
    if ($af == AF_INET6 && substr($bin,0,12) eq ("\0"x10)."\xff\xff") {
        return inet_ntop(AF_INET,substr($bin,12));
    }
    return inet_ntop($af,$bin);
}
sub class {
    my ($addr) = @_;
    return 'sing-box' if $addr =~ /^100[.]127[.]251[.]/;
    return 'AZ-198.18/15' if $addr =~ /^198[.]1[89][.]/;
    return 'loopback' if $addr =~ /^127[.]/ || $addr eq '::1';
    return 'LAN/CGNAT' if $addr =~ /^(?:10[.]|192[.]168[.]|172[.](?:1[6-9]|2\d|3[01])[.]|169[.]254[.]|100[.](?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])[.])/;
    return 'IPv6-local' if $addr =~ /^(?:f[cd]..:|fe[89ab].:)/;
    return $addr =~ /:/ ? 'IPv6-other' : 'IPv4-other';
}
sub ifname {
    my ($candidate) = @_;
    return $candidate =~ /^(?:utun|tun|tap|ppp|ipsec|en|lo|bridge|awdl)\d+$/ ? $candidate : 'other-if';
}
sub refresh_local {
    %ifaces = ();
    open my $ifc, '-|', '/sbin/ifconfig','-a' or do { $errors++; return };
    my $nic;
    while (<$ifc>) {
        if (/^(\S+?):\s/) { $nic = ifname($1); next }
        next unless $nic && /^\s+inet6?\s+(\S+)/;
        my $a = normalize($1) or next;
        $ifaces{$a}{$nic} = 1;
    }
    close $ifc or $errors++;
    $last_map = time;
}
sub label {
    my ($pid) = @_;
    my $name = $names{$pid} // '?';
    return $name if $name =~ /^(?:Claude|Claude Helper(?: [(](?:Renderer|GPU|Plugin)[)])?|claude|claude-code|claude-native|claude-vm|claude-agent|cowork|node|npm|npx|bun|deno|uvx?|python[0-9.]*|curl|git|ssh|zsh|bash|sh|java|ruby|ShipIt|chrome_crashpad_handler|crashpad_handler|com[.]apple[.]Virtualization[.]VirtualMachine)$/;
    return $labels{$name} //= 'app-'.(scalar keys %labels);
}
sub route {
    my ($addr) = @_;
    open my $r, '-|', '/sbin/route', '-n', 'get', ($addr =~ /:/ ? '-inet6' : '-inet'), $addr or return '?';
    my $out = do { local $/; <$r> } // '';
    close $r or return '?';
    return 'REJECT' if $out =~ /\b(?:REJECT|BLACKHOLE)\b/;
    return $out =~ /interface:\s*([a-zA-Z0-9._-]+)/ ? ifname($1) : '?';
}
sub observe {
    my ($data,$who) = @_;
    my ($pid,$fd,$proto,$peer,$state) = ('') x 5;
    my $flush = sub {
        return unless exists $who->{$pid} && $fd ne '' && $proto =~ /^(TCP|UDP)$/;
        if ($peer !~ /->/) {
            $udp_sockets{"$pid/$fd"} = 1 if $proto eq 'UDP';
            return;
        }
        my ($raw,$port) = $peer =~ /->\[?([0-9a-fA-F:.%_a-zA-Z-]+)\]?:(\d+)(?:\s|$)/;
        my $addr = defined($raw) ? normalize($raw) : undef;
        unless ($addr) { $unknown++; return }
        my $status = $proto eq 'UDP' ? 'peer' :
            ($state eq 'ESTABLISHED' ? 'EST' : ($state eq 'SYN_SENT' ? 'SYN' : 'other'));
        my $type = class($addr);
        my $iface = 'local';
        if ($type ne 'loopback') {
            if (!exists $routes{$addr} || time - $routes{$addr}[0] >= 5) {
                $routes{$addr} = [time,route($addr)];
            }
            $iface = $routes{$addr}[1];
        }
        my $p = $port =~ /^(?:53|80|443|853|17891)$/ ? $port : '*';
        my ($raw_src) = $peer =~ /^\[?([0-9a-fA-F:.%_a-zA-Z-]+)\]?:\d+->/;
        my $src = defined($raw_src) ? normalize($raw_src) : undef;
        my $nic = defined($src) && exists($ifaces{$src}) ?
            join('+',sort keys %{$ifaces{$src}}) : '?';
        my $key = join('  ', $who->{$pid}, "$proto/$p", $status, $type, $iface, $nic);
        $groups{$key}{$addr} = 1;
        return if $type eq 'loopback' || ($type eq 'sing-box' && $iface =~ /^utun/ && $nic eq $iface);
        my $id = $peers{$addr} //= 'D'.(scalar keys %peers);
        my $owner = label($pid);
        my $ppid = $parents{$pid} // 0;
        my $parent = exists($who->{$ppid}) ? label($ppid) : '-';
        my $line = join('  ', $id, "$parent > $owner", "$proto/$p", $status, $type, $iface, $nic);
        my $sec = int(time-$start);
        $rows{$line}{first} //= $sec;
        $rows{$line}{last} = $sec;
        $rows{$line}{samples}{$samples} = 1;
    };
    for (@$data) {
        chomp;
        if (/^([pf])(\d+)/) {
            my ($what,$v) = ($1,$2);
            $flush->();
            if ($what eq 'p') { $pid = $v; $fd = '' } else { $fd = $v }
            ($proto,$peer,$state) = ('') x 3;
        } elsif (/^P(.*)/) { $proto = $1 }
        elsif (/^n(.*)/) { $peer = $1 }
        elsif (/^TST=(.*)/) { $state = $1 }
    }
    $flush->();
}
print "75 секунд. Сейчас открой Claude через Claude VPN. Оставь его в покое до 25-й секунды.\n";
print "На 25-й секунде отправь простое сообщение, на 50-й открой сайт во встроенном браузере.\n";
print "Остановить можно через Ctrl+C.\n";
my $next = 25;
$start = time;
while (!$stop && time-$start < $duration) {
    $samples++;
    my %who = apps();
    if (%who) {
        refresh_local() if time-$last_map > 3;
        $with_app++;
        $processes{$_} = 1 for keys %who;
        my $pids = join(',',keys %who);
        open my $ls,'-|','/usr/sbin/lsof','-nP','-a','-p',$pids,'-i','-FpfPnT' or die "Ошибка lsof\n";
        my @data = <$ls>;
        close $ls;
        $errors++ if $? != 0 && $? != 256;
        $with_sockets++ if @data;
        observe(\@data,\%who);
    }
    if (time-$start >= $next) {
        print "25 с. Отправь обычное сообщение в чат.\n" if $next == 25;
        print "50 с. Теперь можно открыть сайт во встроенном браузере.\n" if $next == 50;
        $next += 25;
    }
    sleep 0.6 unless $stop;
}
print "\n--- Claude Connections ---\n";
printf "За %.0f с снимков %d, с приложением %d, с сокетами %d, процессов %d\n",
    time-$start,$samples,$with_app,$with_sockets,scalar keys %processes;
print "Маршруты к двум половинам диапазона sing-box — ",route('100.127.251.1')," / ",route('100.127.251.129'),"\n";
print "Группа  протокол/порт  состояние  диапазон  маршрут  источник  число разных IP\n";
for my $k (sort keys %groups) { print "$k  ",scalar(keys %{$groups{$k}}),"\n" }
print "Нет видимых удалённых адресов. Результат недостаточен.\n" unless %groups;
print "UDP без удалённого адреса — ",scalar(keys %udp_sockets),". Ошибок команд — $errors, не разобрано наблюдений — $unknown.\n";
print "Подробности вне обычной пары sing-box + utun. Время в секундах от запуска.\n";
print "Метка  родитель > процесс  протокол/порт  состояние  диапазон  маршрут  источник  первый–последний  снимки\n";
for my $k (sort keys %rows) {
    my $row = $rows{$k};
    print "$k  $row->{first}–$row->{last}  ",scalar(keys %{$row->{samples}}),"\n";
}
print "Других назначений не замечено.\n" if %groups && !%rows;
print "--- Конец сводки ---\n";
print "Источник — интерфейс с локальным адресом сокета. Метка D — отдельный IP назначения.\n";
print "Таблица не определяет страну выхода. Короткие соединения, виртуальная машина и внешние браузеры могут остаться невидимыми.\n";
PERL

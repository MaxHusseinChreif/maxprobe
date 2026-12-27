import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// The PC's DNS servers. With a VPN or virtual machines there are several, and
/// some don't answer.
Future<List<String>> pcDnsServers() async {
  final String text;
  if (Platform.isWindows) {
    final r = await Process.run('powershell', [
      ...['-NoProfile', '-NonInteractive', '-Command'],
      '(Get-DnsClientServerAddress -AddressFamily IPv4).ServerAddresses',
    ]);
    text = '${r.stdout}';
  } else {
    final f = File('/etc/resolv.conf');
    text = f.existsSync() ? f.readAsStringSync() : '';
  }
  return {
    for (final m in RegExp(r'\b\d+(\.\d+){3}\b').allMatches(text))
      if (m[0] != '0.0.0.0') m[0]!,
  }.toList();
}

/// The emulator uses only one DNS server and may pick a dead one, so this finds
/// one that knows [host], and other names too if possible. Null if none does.
Future<String?> workingDns(
  String? host, {
  List<String>? servers,
  int port = 53,
}) async {
  final all = servers ?? await pcDnsServers();
  const other = 'google.com';
  final results = await Future.wait([
    for (final s in all)
      Future.wait([
        dnsAnswers(s, host ?? other, port: port),
        dnsAnswers(s, other, port: port),
      ]),
  ]);
  String? found;
  for (final (i, r) in results.indexed) {
    if (r[0] && r[1]) return all[i];
    if (r[0]) found ??= all[i];
  }
  return found;
}

/// Whether [server] has an address for [name].
Future<bool> dnsAnswers(String server, String name, {int port = 53}) async {
  // A plain address needs no lookup.
  if (InternetAddress.tryParse(name) != null) return true;
  RawDatagramSocket? socket;
  try {
    socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final s = socket;
    final reply = Completer<bool>();
    s.listen((event) {
      final d = event == RawSocketEvent.read ? s.receive() : null;
      if (d == null || d.data.length < 12 || reply.isCompleted) return;
      // No error, and at least one answer.
      reply.complete(d.data[3] & 0x0f == 0 && d.data[6] + d.data[7] > 0);
    }, onError: (_) {});
    final question = Uint8List.fromList([
      ...[7, 9, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0],
      for (final l in name.split('.')) ...[l.length, ...l.codeUnits],
      ...[0, 0, 1, 0, 1],
    ]);
    s.send(question, InternetAddress(server), port);
    return await reply.future.timeout(
      const Duration(seconds: 3),
      onTimeout: () => false,
    );
  } on SocketException {
    return false;
  } finally {
    socket?.close();
  }
}

import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import 'database.dart';

const _question = 'Qui vous a donné le lien de ce site ?';
const _answered = 'answered';

/// Adds, at /api/question, one question for the visitors named in [askWho] (lowercase): who gave them
/// the link. Asked until they answer; the answer is an `answered` row of the
/// activity log, its text in the film column.
void addQuestionRoutes(
  Router r, {
  required CineseedDb db,
  required Set<String> askWho,
}) {
  String? who(Request req) {
    final name = req.headers['x-cineseed-user'];
    return name == null ? null : Uri.decodeComponent(name).trim();
  }

  bool asked(String? name) =>
      name != null &&
      askWho.contains(name.toLowerCase()) &&
      !db.hasDone(name, _answered);

  Response json(Object body, [int status = 200]) => Response(
    status,
    body: jsonEncode(body),
    headers: {'content-type': 'application/json'},
  );

  r
    ..get('/api/question', (Request req) {
      return json({'question': asked(who(req)) ? _question : null});
    })
    ..post('/api/question', (Request req) async {
      final name = who(req);
      if (!asked(name)) return json({'error': 'not asked'}, 403);
      final body = jsonDecode(await req.readAsString());
      final answer = body is Map
          ? (body['answer'] as String? ?? '').trim()
          : '';
      if (answer.isEmpty || answer.length > 500) {
        return json({'error': 'answer must be 1–500 characters'}, 400);
      }
      final conn =
          req.context['shelf.io.connection_info'] as HttpConnectionInfo?;
      final ip =
          req.headers['x-forwarded-for']?.split(',').first.trim() ??
          conn?.remoteAddress.address ??
          '?';
      db.logActivity(
        who: name!,
        ip: ip,
        action: _answered,
        hash: '',
        title: answer,
      );
      stdout.writeln('activity: $name ($ip) $_answered "$answer"');
      return json({'ok': true});
    });
}

import 'dart:math';

import 'package:dio/dio.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:web/web.dart' as web;

import 'providers.dart' show apiBase;

/// The visitor's name, asked once and kept in this browser. The backend logs
/// it with every film added, downloaded or watched.
abstract final class Visitor {
  static const _key = 'cineseed.name';

  static String? get name {
    final v = web.window.localStorage.getItem(_key)?.trim();
    return v == null || v.isEmpty ? null : v;
  }

  static set name(String? v) => web.window.localStorage.setItem(_key, v ?? '');

  /// A random id for this browser, made on first use. The backend runs one
  /// ffmpeg per viewer, so people watching the same film don't share one.
  static String get id {
    const key = 'cineseed.viewer';
    final storage = web.window.localStorage;
    final v = storage.getItem(key);
    if (v != null && v.isNotEmpty) return v;
    final r = Random.secure();
    final id = [
      for (var i = 0; i < 8; i++)
        r.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
    storage.setItem(key, id);
    return id;
  }
}

/// Shows [child] once the visitor has given a name, and answered the question
/// the backend may have for them (who gave them the link); until then, only a
/// form asking for it.
class NameGate extends HookWidget {
  const NameGate({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final name = useState(Visitor.name);
    final question = useState<String?>(null);
    final dio = useMemoized(() => Dio(BaseOptions(baseUrl: apiBase)));
    Options as(String who) =>
        Options(headers: {'x-cineseed-user': Uri.encodeComponent(who)});

    useEffect(() {
      final who = name.value;
      if (who == null) return null;
      dio
          .get<Map<String, dynamic>>('/api/question', options: as(who))
          .then((r) => question.value = r.data?['question'] as String?);
      return null;
    }, [name.value]);

    final Widget form;
    if (name.value == null) {
      form = _TextForm(
        title: 'Who are you?',
        label: 'Your name',
        onSubmit: (v) {
          Visitor.name = v;
          name.value = v;
        },
      );
    } else if (question.value != null) {
      form = _TextForm(
        title: question.value!,
        label: 'Votre réponse',
        onSubmit: (v) async {
          await dio.post<void>(
            '/api/question',
            data: {'answer': v},
            options: as(name.value!),
          );
          question.value = null;
        },
      );
    } else {
      return child;
    }

    // Above the router's Navigator: the text field needs an Overlay of its own.
    // The entry's builder only runs for what it creates, so the form is its own
    // widget: one built here would keep its first (disabled) button forever.
    return Overlay(
      key: ValueKey(question.value),
      initialEntries: [OverlayEntry(builder: (_) => form)],
    );
  }
}

class _TextForm extends HookWidget {
  const _TextForm({
    required this.title,
    required this.label,
    required this.onSubmit,
  });

  final String title;
  final String label;
  final ValueChanged<String> onSubmit;

  @override
  Widget build(BuildContext context) {
    final field = useTextEditingController();
    useListenable(field);

    void submit() {
      final v = field.text.trim();
      if (v.isNotEmpty) onSubmit(v);
    }

    return Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(title, style: Theme.of(context).textTheme.headlineSmall),
                const SizedBox(height: 16),
                TextField(
                  controller: field,
                  autofocus: true,
                  decoration: InputDecoration(labelText: label),
                  onSubmitted: (_) => submit(),
                ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: field.text.trim().isEmpty ? null : submit,
                  child: const Text('Continue'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

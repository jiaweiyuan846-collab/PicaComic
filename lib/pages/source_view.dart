import 'package:flutter/material.dart';
import 'package:pica_comic/foundation/session_gate.dart';

/// Recreate read-only views that cache script callbacks, options or tab lists
/// only when the source registry has finished changing. Keep readers and
/// editable forms mounted so their position and drafts survive a restore.
class SourceView extends StatelessWidget {
  const SourceView({required this.builder, super.key});

  final WidgetBuilder builder;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
        valueListenable: SessionGate.restored,
        builder: (_, epoch, __) => Builder(
          key: ValueKey(epoch),
          builder: builder,
        ),
      );
}

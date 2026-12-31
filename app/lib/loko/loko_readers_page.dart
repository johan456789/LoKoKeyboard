import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:localsend_app/loko/loko_pairing_page.dart';
import 'package:localsend_app/loko/loko_provider.dart';
import 'package:localsend_app/loko/loko_readers.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// Paired readers, each removable, and a way to pair another.
class LokoReadersPage extends StatelessWidget {
  const LokoReadersPage({super.key});

  Future<void> _remove(BuildContext context, PairedReader reader) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Remove ${reader.name}?'),
        content: Text('This phone forgets ${reader.name} and tells it to remove this phone. To type on it again, pair again.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('Remove')),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) {
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    final outcome = await context.ref.notifier(lokoProvider).remove(reader);
    messenger.showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 6),
        content: Text(switch (outcome) {
          RemoveOutcome.removedOnReader => 'Removed. ${reader.name} no longer accepts this phone.',
          RemoveOutcome.forgottenLocally =>
            'Removed on this phone only: ${reader.name} could not be reached. It still lists this phone until you remove it there.',
        }),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final readers = context.watch(lokoProvider.select((s) => s.readers));
    final format = DateFormat('d MMM');
    return Scaffold(
      appBar: AppBar(leading: const BackButton(), title: const Text('Readers')),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: readers.isEmpty
                  ? const Center(child: Text('No readers paired'))
                  : ListView(
                      children: [
                        for (final r in readers)
                          ListTile(
                            leading: const Icon(Icons.chrome_reader_mode_outlined),
                            title: Text(r.name),
                            subtitle: Text('Paired ${format.format(r.pairedAt)}'),
                            trailing: IconButton(
                              tooltip: 'Remove',
                              icon: const Icon(Icons.delete_outline),
                              onPressed: () => unawaited(_remove(context, r)),
                            ),
                          ),
                      ],
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              child: FilledButton.icon(
                onPressed: () => unawaited(Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const LokoScanPage()))),
                icon: const Icon(Icons.qr_code_scanner),
                label: const Text('Pair a reader'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

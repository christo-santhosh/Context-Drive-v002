import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:latlong2/latlong.dart';

import '../../models/hazard_record.dart';
import '../../models/road_hazard.dart';
import '../../services/cloud_sync_service.dart';

/// Input result returned when the user submits a manual simulated hazard.
class DemoHazardDraft {
  final RoadHazardClass hazardClass;
  final int severity;
  final double confidence;
  final LatLng location;
  final String? description;
  final bool shareToDemoFeed;

  const DemoHazardDraft({
    required this.hazardClass,
    required this.severity,
    required this.confidence,
    required this.location,
    this.description,
    this.shareToDemoFeed = false,
  });
}

/// Dialog for creating a simulated demo hazard using either a tapped map
/// coordinate, the simulated vehicle coordinate, or manually entered lat/lon.
Future<DemoHazardDraft?> showAddDemoHazardDialog(
  BuildContext context, {
  required LatLng initialLocation,
  required bool cloudConfigured,
}) {
  return showModalBottomSheet<DemoHazardDraft>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF141820),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) => _AddDemoHazardSheet(
      initialLocation: initialLocation,
      cloudConfigured: cloudConfigured,
    ),
  );
}

class _AddDemoHazardSheet extends StatefulWidget {
  const _AddDemoHazardSheet({
    required this.initialLocation,
    required this.cloudConfigured,
  });

  final LatLng initialLocation;
  final bool cloudConfigured;

  @override
  State<_AddDemoHazardSheet> createState() => _AddDemoHazardSheetState();
}

class _AddDemoHazardSheetState extends State<_AddDemoHazardSheet> {
  RoadHazardClass _hazardClass = RoadHazardClass.pothole;
  DemoSeverityPreset _severity = DemoSeverityPreset.high;
  double _confidence = 0.88;
  bool _shareToDemoFeed = false;
  late final TextEditingController _latCtrl;
  late final TextEditingController _lonCtrl;
  final TextEditingController _descCtrl = TextEditingController();
  String? _error;

  @override
  void initState() {
    super.initState();
    _latCtrl = TextEditingController(text: widget.initialLocation.latitude.toStringAsFixed(6));
    _lonCtrl = TextEditingController(text: widget.initialLocation.longitude.toStringAsFixed(6));
  }

  @override
  void dispose() {
    _latCtrl.dispose();
    _lonCtrl.dispose();
    _descCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final lat = double.tryParse(_latCtrl.text.trim());
    final lon = double.tryParse(_lonCtrl.text.trim());
    if (lat == null || lat < -90 || lat > 90) {
      setState(() => _error = 'Enter a valid latitude (-90 to 90).');
      return;
    }
    if (lon == null || lon < -180 || lon > 180) {
      setState(() => _error = 'Enter a valid longitude (-180 to 180).');
      return;
    }
    Navigator.of(context).pop(
      DemoHazardDraft(
        hazardClass: _hazardClass,
        severity: _severity.score,
        confidence: _confidence,
        location: LatLng(lat, lon),
        description: _descCtrl.text.trim().isEmpty ? null : _descCtrl.text.trim(),
        shareToDemoFeed: _shareToDemoFeed,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + bottomInset),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(Icons.science, color: Colors.purpleAccent, size: 20),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Add Simulated Demo Hazard',
                    style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close, color: Colors.white54),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            const Text(
              'Clearly tagged DEMO / SIMULATED. Never uploaded as real physical road data.',
              style: TextStyle(color: Colors.purpleAccent, fontSize: 11.5),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<RoadHazardClass>(
              initialValue: _hazardClass,
              dropdownColor: const Color(0xFF1E2430),
              decoration: const InputDecoration(
                labelText: 'Hazard Type',
                border: OutlineInputBorder(),
                isDense: true,
              ),
              items: RoadHazardClass.values
                  .map((c) => DropdownMenuItem(value: c, child: Text(c.displayName)))
                  .toList(),
              onChanged: (v) {
                if (v != null) setState(() => _hazardClass = v);
              },
            ),
            const SizedBox(height: 12),
            const Text('Severity', style: TextStyle(color: Colors.white70, fontSize: 12)),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              children: DemoSeverityPreset.values
                  .map(
                    (preset) => ChoiceChip(
                      label: Text('${preset.label} (${preset.score})'),
                      selected: _severity == preset,
                      onSelected: (_) => setState(() => _severity = preset),
                    ),
                  )
                  .toList(),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Text(
                  'Confidence: ${(_confidence * 100).round()}%',
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
                Expanded(
                  child: Slider(
                    value: _confidence,
                    min: 0.30,
                    max: 1.0,
                    divisions: 14,
                    onChanged: (v) => setState(() => _confidence = v),
                  ),
                ),
              ],
            ),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _latCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                    decoration: const InputDecoration(
                      labelText: 'Latitude',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _lonCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                    decoration: const InputDecoration(
                      labelText: 'Longitude',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _descCtrl,
              maxLength: 120,
              decoration: const InputDecoration(
                labelText: 'Description (optional)',
                hintText: 'e.g. Deep pothole placed by User A',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text(
                'Share to isolated demo feed',
                style: TextStyle(color: Colors.white, fontSize: 13),
              ),
              subtitle: Text(
                widget.cloudConfigured
                    ? 'Uploads to separate demo_shared_hazards table (simulated).'
                    : 'Queues for demo share once Supabase is configured or via JSON.',
                style: const TextStyle(color: Colors.white54, fontSize: 11),
              ),
              value: _shareToDemoFeed,
              onChanged: (v) => setState(() => _shareToDemoFeed = v),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(_error!, style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
              ),
            ElevatedButton.icon(
              icon: const Icon(Icons.save),
              label: const Text('Save Demo Hazard'),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.purpleAccent,
                foregroundColor: Colors.black,
              ),
              onPressed: _submit,
            ),
          ],
        ),
      ),
    );
  }
}

/// Dialog for entering manual latitude/longitude coordinates.
Future<LatLng?> showManualCoordDialog(
  BuildContext context, {
  required String title,
  required LatLng initial,
}) {
  final latCtrl = TextEditingController(text: initial.latitude.toStringAsFixed(6));
  final lonCtrl = TextEditingController(text: initial.longitude.toStringAsFixed(6));
  String? error;

  return showDialog<LatLng>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        backgroundColor: const Color(0xFF141820),
        title: Text(title, style: const TextStyle(color: Colors.white, fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: latCtrl,
              keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
              decoration: const InputDecoration(labelText: 'Latitude', isDense: true),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: lonCtrl,
              keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
              decoration: const InputDecoration(labelText: 'Longitude', isDense: true),
            ),
            if (error != null) ...[
              const SizedBox(height: 8),
              Text(error!, style: const TextStyle(color: Colors.redAccent, fontSize: 12)),
            ],
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () {
              final lat = double.tryParse(latCtrl.text.trim());
              final lon = double.tryParse(lonCtrl.text.trim());
              if (lat == null || lat < -90 || lat > 90 || lon == null || lon < -180 || lon > 180) {
                setState(() => error = 'Enter valid coordinates.');
                return;
              }
              Navigator.of(ctx).pop(LatLng(lat, lon));
            },
            child: const Text('Apply'),
          ),
        ],
      ),
    ),
  );
}

/// Dialog for configuring Supabase URL/Anon Key at runtime (no secrets in code).
Future<bool> showCloudConfigDialog(
  BuildContext context,
  CloudSyncService syncService,
) async {
  final urlCtrl = TextEditingController(text: syncService.supabaseUrl);
  final keyCtrl = TextEditingController(text: syncService.supabaseAnonKey);

  final saved = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: const Color(0xFF141820),
      title: const Text('Community Cloud Sync', style: TextStyle(color: Colors.white, fontSize: 16)),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Anonymous Reporter ID: ${syncService.reporterId}',
              style: const TextStyle(color: Colors.white60, fontSize: 11, fontFamily: 'monospace'),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: urlCtrl,
              decoration: const InputDecoration(
                labelText: 'Supabase Project URL',
                hintText: 'https://<project>.supabase.co',
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: keyCtrl,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Supabase Anon Key',
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Status: ${syncService.statusMessage}\n'
              'Physical table: road_hazards • Demo table: demo_shared_hazards',
              style: const TextStyle(color: Colors.white54, fontSize: 11),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Close')),
        ElevatedButton(
          onPressed: () {
            syncService.configure(url: urlCtrl.text, anonKey: keyCtrl.text);
            Navigator.of(ctx).pop(true);
          },
          child: const Text('Save'),
        ),
      ],
    ),
  );
  return saved == true;
}

/// Zero-backend JSON share/import dialog so evaluators can transfer simulated
/// demo hazards from User A to User B even offline without Supabase.
Future<void> showDemoShareJsonDialog(
  BuildContext context, {
  required Future<String> Function() exportJson,
  required Future<int> Function(String raw) importJson,
}) async {
  final importCtrl = TextEditingController();
  String? exported;
  String? status;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        backgroundColor: const Color(0xFF141820),
        title: const Text('Share / Import Demo Hazards (Simulated)', style: TextStyle(color: Colors.white, fontSize: 15)),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Transfer simulated hazards between User A and User B offline. '
                'Imported items are strictly tagged DEMO / SIMULATED.',
                style: TextStyle(color: Colors.white60, fontSize: 11.5),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                icon: const Icon(Icons.copy, size: 16),
                label: const Text('Copy User A Demo JSON'),
                onPressed: () async {
                  exported = await exportJson();
                  await Clipboard.setData(ClipboardData(text: exported!));
                  setState(() => status = 'Copied simulated demo JSON to clipboard.');
                },
              ),
              const SizedBox(height: 12),
              TextField(
                controller: importCtrl,
                maxLines: 4,
                style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
                decoration: const InputDecoration(
                  labelText: 'Paste shared demo JSON (User B)',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              ElevatedButton.icon(
                icon: const Icon(Icons.download, size: 16),
                label: const Text('Import as Simulated Demo Hazards'),
                onPressed: () async {
                  try {
                    final n = await importJson(importCtrl.text);
                    setState(() => status = 'Imported $n simulated demo hazard(s).');
                  } catch (e) {
                    setState(() => status = 'Invalid JSON: $e');
                  }
                },
              ),
              if (status != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(status!, style: const TextStyle(color: Colors.cyanAccent, fontSize: 11.5)),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Done')),
        ],
      ),
    ),
  );
  importCtrl.dispose();
}

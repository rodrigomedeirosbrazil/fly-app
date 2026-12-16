import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../protocol/config_groups.dart';
import '../../protocol/settings_validation.dart';
import '../../state/config_editor.dart';
import 'number_input.dart';
import 'settings_card.dart';

class PowerSettingsScreen extends StatefulWidget {
  const PowerSettingsScreen({
    super.key,
    required this.editor,
    required this.config,
    required this.armed,
    required this.sensorVolts,
    this.hasVoltageSensor = true,
    this.defaultDividerRatio,
    this.cellCountWarning,
  });

  final ConfigEditor editor;
  final PowerConfig? config;
  final bool armed;

  /// The pack voltage the controller is reading right now, or null when its
  /// signal state is not Valid. Calibration needs a number that is true at the
  /// moment it is applied, which is why this arrives live rather than as a
  /// snapshot.
  final double? sensorVolts;

  /// INFO capability `0x0002`. A controller with no voltage divider has
  /// nothing to calibrate, and the portal hides the section for it.
  final bool hasVoltageSensor;

  /// The board's factory ratio from INFO, or null on firmware that does not
  /// send it — then neither the label nor the restore button appears.
  final double? defaultDividerRatio;

  /// From `cellCountWarning()`: the BMS or the voltage disagrees with the
  /// configured cell count.
  final String? cellCountWarning;

  @override
  State<PowerSettingsScreen> createState() => _PowerSettingsScreenState();
}

class _PowerSettingsScreenState extends State<PowerSettingsScreen> {
  late TextEditingController _minVoltageCellController;
  late TextEditingController _maxVoltageCellController;
  late TextEditingController _cellsController;
  late TextEditingController _capacityCustomController;
  late TextEditingController _bmsReferenceController;

  int? _selectedCapacityPreset;
  bool _showCustomCapacity = false;

  @override
  void initState() {
    super.initState();
    _initializeControllers();
    _powerControlEnabled = widget.config?.powerControlEnabled ?? false;
    for (final c in _controllers) {
      c.addListener(_onFieldChanged);
    }
  }

  void _onFieldChanged() => setState(() {});

  void _initializeControllers() {
    final p = widget.config;

    // Voltage controllers: per-cell format
    final cells = p?.seriesCells ?? kV1SeriesCells;
    final minPerCell = p != null ? (p.minVoltageMv / 1000) / cells : 0.0;
    final maxPerCell = p != null ? (p.maxVoltageMv / 1000) / cells : 0.0;

    _cellsController = TextEditingController(text: p != null ? '$cells' : '');

    _minVoltageCellController = TextEditingController(
      text: p != null ? minPerCell.toStringAsFixed(2) : '',
    );
    _maxVoltageCellController = TextEditingController(
      text: p != null ? maxPerCell.toStringAsFixed(2) : '',
    );

    // Capacity: determine if it's a preset or custom
    String capacityCustomText = '';
    if (p != null) {
      if (p.capacityMah == 18000) {
        _selectedCapacityPreset = 18000;
        _showCustomCapacity = false;
      } else if (p.capacityMah == 34000) {
        _selectedCapacityPreset = 34000;
        _showCustomCapacity = false;
      } else if (p.capacityMah == 65000) {
        _selectedCapacityPreset = 65000;
        _showCustomCapacity = false;
      } else {
        _selectedCapacityPreset = null;
        _showCustomCapacity = true;
        final ahValue = p.capacityMah / 1000;
        // If it's a whole number, display without decimal
        capacityCustomText = ahValue == ahValue.toInt()
            ? ahValue.toInt().toString()
            : ahValue.toString();
      }
    } else {
      _selectedCapacityPreset = null;
      _showCustomCapacity = false;
    }

    _capacityCustomController = TextEditingController(text: capacityCustomText);
    _bmsReferenceController = TextEditingController();
  }

  @override
  void didUpdateWidget(PowerSettingsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.config != widget.config) {
      _minVoltageCellController.dispose();
      _maxVoltageCellController.dispose();
      _cellsController.dispose();
      _capacityCustomController.dispose();
      _bmsReferenceController.dispose();
      _initializeControllers();
    }
  }

  List<TextEditingController> get _controllers => [
        _minVoltageCellController,
        _maxVoltageCellController,
        _cellsController,
        _capacityCustomController,
        _bmsReferenceController,
      ];

  @override
  void dispose() {
    for (final c in _controllers) {
      c.removeListener(_onFieldChanged);
      c.dispose();
    }
    _pinController.dispose();
    super.dispose();
  }

  /// Local, not read from `widget.config`, because the pilot can change it.
  /// The firmware gates every derating path on this flag, so a screen that
  /// displayed it without letting it move would leave the web portal as the
  /// only way to turn power limiting off.
  late bool _powerControlEnabled;

  int get _version => widget.config?.protocolVersion ?? 1;

  bool get _hasCellField => _version == 2;

  /// The count the pack values are computed with: the field on v2 (null when
  /// unreadable), the fixed 14 on v1.
  int? get _cells {
    final c = widget.config;
    if (c == null) return null;
    if (!_hasCellField) return c.seriesCells;
    final v = parseSetting(_cellsController.text);
    return v != null && v == v.roundToDouble() ? v.toInt() : null;
  }

  SettingsError _validatePower() {
    if (widget.config == null) return SettingsError.none;

    // Null, not zero: `abc` -- or `3,15` before parseSetting understood the
    // comma -- must not read as a deliberate 0 V.
    final minPerCell = parseSetting(_minVoltageCellController.text);
    final maxPerCell = parseSetting(_maxVoltageCellController.text);
    final cells = _cells;
    if (minPerCell == null || maxPerCell == null || cells == null) {
      return SettingsError.invalidNumber;
    }
    if (_showCustomCapacity &&
        parseSetting(_capacityCustomController.text) == null) {
      return SettingsError.invalidNumber;
    }

    final minVoltageMv = (minPerCell * cells * 1000).round();
    final maxVoltageMv = (maxPerCell * cells * 1000).round();

    final capacityMah = _getSelectedCapacityMah();

    return validatePower(
      capacityMah: capacityMah,
      minVoltageMv: minVoltageMv,
      maxVoltageMv: maxVoltageMv,
      dividerRatio: widget.config?.voltageDividerRatio ?? 0,
      seriesCells: cells,
      protocolVersion: _version,
    );
  }

  int _getSelectedCapacityMah() {
    if (_selectedCapacityPreset != null) {
      return _selectedCapacityPreset!;
    }
    if (_showCustomCapacity) {
      final ahValue = parseSetting(_capacityCustomController.text) ?? 0;
      return (ahValue * 1000).toInt();
    }
    return 0;
  }

  double _getMinVoltageMv() {
    final minPerCell = parseSetting(_minVoltageCellController.text) ?? 0;
    return minPerCell * (_cells ?? kV1SeriesCells) * 1000;
  }

  double _getMaxVoltageMv() {
    final maxPerCell = parseSetting(_maxVoltageCellController.text) ?? 0;
    return maxPerCell * (_cells ?? kV1SeriesCells) * 1000;
  }

  double _getPackTotalMin() {
    final minPerCell = parseSetting(_minVoltageCellController.text) ?? 0;
    return minPerCell * (_cells ?? kV1SeriesCells);
  }

  double _getPackTotalMax() {
    final maxPerCell = parseSetting(_maxVoltageCellController.text) ?? 0;
    return maxPerCell * (_cells ?? kV1SeriesCells);
  }

  double? _getComputedCalibrationRatio() {
    if (widget.sensorVolts == null || widget.sensorVolts == 0) return null;

    final bmsRef = parseSetting(_bmsReferenceController.text);
    if (bmsRef == null) return null;

    final currentRatio = widget.config?.voltageDividerRatio ?? 0;
    if (currentRatio == 0) return null;

    return currentRatio * (bmsRef / widget.sensorVolts!);
  }

  bool _isCalibrationValid() {
    if (widget.sensorVolts == null) return false;

    final bmsRef = parseSetting(_bmsReferenceController.text);
    if (bmsRef == null) return false;

    final refError = validateCalibrationReference(bmsRef);
    if (refError != SettingsError.none) return false;

    final computedRatio = _getComputedCalibrationRatio();
    if (computedRatio == null) return false;

    final ratioError = validateDividerRatio(computedRatio);
    if (ratioError != SettingsError.none) return false;

    return true;
  }

  /// What the last save tried to write, so a save that needs the PIN resends
  /// exactly that. Rebuilding from `widget.config` threw away a calibration;
  /// rebuilding from the fields would lose the ratio, which is not a field.
  PowerConfig? _pending;

  PowerConfig _configWithRatio(double ratio) => PowerConfig(
        capacityMah: _getSelectedCapacityMah(),
        minVoltageMv: _getMinVoltageMv().round(),
        maxVoltageMv: _getMaxVoltageMv().round(),
        powerControlEnabled: _powerControlEnabled,
        voltageDividerRatio: ratio,
        protocolVersion: widget.config?.protocolVersion ?? 1,
        seriesCells: _cells ?? widget.config?.seriesCells ?? kV1SeriesCells,
        referenceCurrentA: widget.config?.referenceCurrentA ?? 0,
      );

  Future<void> _save(PowerConfig config, {String? pin}) async {
    // Checked here rather than only on the buttons: a confirmation dialog or a
    // PIN prompt can outlive the moment the aircraft arms, and the editor asks
    // for the PIN before the firmware gets to refuse with ErrState.
    if (widget.armed) {
      _showSnackBar('Recusado: a aeronave está armada');
      return;
    }
    _pending = config;
    await _handleSaveOutcome(await widget.editor.savePower(config, pin: pin));
  }

  /// Within half a hundredth: the wire carries hundredths, so anything closer
  /// is the same number.
  bool get _atDefault {
    final d = widget.defaultDividerRatio;
    final c = widget.config?.voltageDividerRatio;
    return d != null && c != null && (c - d).abs() < 0.005;
  }

  Future<void> _confirmRestoreDivider() async {
    final d = widget.defaultDividerRatio;
    if (d == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Restaurar divisor padrão'),
        content: Text(
          'O divisor volta para ${d.toStringAsFixed(2)} e a calibração atual '
          'é descartada.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancelar'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Restaurar'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _save(_configWithRatio(d));
  }

  Future<void> _savePower() =>
      _save(_configWithRatio(widget.config?.voltageDividerRatio ?? 0));

  Future<void> _applyCalibration() async {
    final newRatio = _getComputedCalibrationRatio();
    if (newRatio == null) return;
    await _save(_configWithRatio(newRatio));
  }

  Future<void> _handleSaveOutcome(SaveOutcome outcome) async {
    if (!mounted) return;

    switch (outcome) {
      case SaveOk(:final power):
        _showSnackBar('Gravado');
        if (power != null) {
          final minPerCell = (power.minVoltageMv / 1000) / power.seriesCells;
          final maxPerCell = (power.maxVoltageMv / 1000) / power.seriesCells;
          _cellsController.text = '${power.seriesCells}';
          _minVoltageCellController.text = minPerCell.toStringAsFixed(2);
          _maxVoltageCellController.text = maxPerCell.toStringAsFixed(2);
          _powerControlEnabled = power.powerControlEnabled;

          // Update capacity display
          if (power.capacityMah == 18000) {
            _selectedCapacityPreset = 18000;
            _showCustomCapacity = false;
          } else if (power.capacityMah == 34000) {
            _selectedCapacityPreset = 34000;
            _showCustomCapacity = false;
          } else if (power.capacityMah == 65000) {
            _selectedCapacityPreset = 65000;
            _showCustomCapacity = false;
          } else {
            _selectedCapacityPreset = null;
            _showCustomCapacity = true;
            _capacityCustomController.text =
                (power.capacityMah / 1000).toString();
          }
        }
      case SaveNeedsPin(:final sessionLost):
        if (sessionLost) {
          _showSnackBar('O controlador encerrou a sessão. Digite o PIN de novo.');
        }
        _showPinDialog();
      case SaveWrongPin():
        _showSnackBar('PIN incorreto');
      case SaveRefusedArmed():
        _showSnackBar('Recusado: a aeronave está armada');
      case SaveRejectedByController():
        _showSnackBar(
            'O controlador recusou o valor — o app e o firmware discordam sobre a faixa válida');
      case SaveUnsupported():
        _showSnackBar('Este firmware não aceita gravação');
      case SaveBusy():
        _showSnackBar('O controlador está ocupado');
      case SaveFailed(:final cause):
        _showSnackBar(cause == SaveFailure.linkLost
            ? 'A conexão caiu antes de gravar'
            : 'O controlador não respondeu. Tente de novo.');
    }
  }

  void _showSnackBar(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  /// Owned by the screen, not by the dialog. Disposing it when the dialog
  /// closes destroys it while the TextField holding it is still mounted --
  /// Navigator.pop only starts the teardown, and the exit animation outlives
  /// even the Future showDialog returns. Outliving every dialog is simpler
  /// than racing one.
  final TextEditingController _pinController = TextEditingController();

  void _showPinDialog() {
    _pinController.clear();
    // The dialog returns the PIN rather than acting inside its own button.
    // Disposing the controller in the handler destroys it while the TextField
    // that holds it is still mounted -- Navigator.pop only starts the route
    // teardown -- and the framework asserts. This path had no test until one
    // drove SaveNeedsPin, which is why it survived.
    showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('PIN'),
        content: TextField(
          controller: _pinController,
          obscureText: true,
          keyboardType: TextInputType.number,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Digite o PIN'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancelar'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, _pinController.text),
            child: const Text('OK'),
          ),
        ],
      ),
    ).then((pin) async {
      if (pin == null || !mounted) return;

      // Resends what the pilot asked to save, not a rebuild from widget.config:
      // that discarded a calibration while still reporting success.
      final pending = _pending;
      if (pending == null) return;
      await _save(pending, pin: pin);
    });
  }

  @override
  Widget build(BuildContext context) {
    final powerError = _validatePower();
    final powerErrorMessage =
        messageFor(powerError, protocolVersion: _version);

    final saveDisabled = widget.config == null ||
        widget.armed ||
        powerError != SettingsError.none;

    final minPackVoltage = _getPackTotalMin();
    final maxPackVoltage = _getPackTotalMax();

    final computedRatio = _getComputedCalibrationRatio();
    final calibrationValid = _isCalibrationValid();

    // Calibrate and restore write the whole group built from the form, so they
    // answer to the same gates as Salvar: an unreadable field is not a zero.
    final canWriteGroup = !widget.armed &&
        widget.config != null &&
        powerError == SettingsError.none;

    final calibrationRefError = !calibrationValid &&
            _bmsReferenceController.text.isNotEmpty
        ? messageFor(validateCalibrationReference(
            parseSetting(_bmsReferenceController.text) ?? 0))
        : null;

    final messages = <String>[
      ?powerErrorMessage,
      ?calibrationRefError,
      if (widget.armed)
        'Não é possível gravar enquanto a aeronave está armada',
    ];

    return Scaffold(
      appBar: AppBar(
        title: const Text('Bateria e Energia'),
      ),
      body: Column(
        children: [
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Capacity section
                  SettingsCard(
                    title: 'CAPACIDADE',
                    children: [
                      DropdownButton<int?>(
                        value: _selectedCapacityPreset,
                        isExpanded: true,
                        onChanged: (value) {
                          setState(() {
                            _selectedCapacityPreset = value;
                            _showCustomCapacity = value == null;
                          });
                        },
                        items: [
                          const DropdownMenuItem(value: 18000, child: Text('18 Ah')),
                          const DropdownMenuItem(value: 34000, child: Text('34 Ah')),
                          const DropdownMenuItem(value: 65000, child: Text('65 Ah')),
                          const DropdownMenuItem(
                            value: null,
                            child: Text('Personalizado (inserir valor)'),
                          ),
                        ],
                      ),
                      if (_showCustomCapacity) ...[
                        const SizedBox(height: 12),
                        TextField(
                          key: const Key('capacity-custom'),
                          controller: _capacityCustomController,
                          decoration: const InputDecoration(
                            labelText: 'Capacidade (Ah)',
                            border: OutlineInputBorder(),
                          ),
                          keyboardType: kSettingsKeyboard,
                          inputFormatters: kSettingsFormatters,
                        ),
                      ],
                    ],
                  ),
                  // Voltage section
                  SettingsCard(
                    title: 'TENSÕES POR CÉLULA',
                    children: [
                      if (_hasCellField) ...[
                        TextField(
                          key: const Key('series-cells'),
                          controller: _cellsController,
                          decoration: const InputDecoration(
                            labelText: 'Número de células',
                            border: OutlineInputBorder(),
                            helperText: '10 a 26',
                          ),
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            FilteringTextInputFormatter.digitsOnly,
                          ],
                        ),
                        if (widget.cellCountWarning != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text(
                              widget.cellCountWarning!,
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.error,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        if (_cells != widget.config?.seriesCells)
                          const Padding(
                            padding: EdgeInsets.only(top: 8),
                            child: Text(
                              'Confira o carregador: a tensão de carga muda '
                              'com o número de células.',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                        const SizedBox(height: 12),
                      ],
                      TextField(
                        key: const Key('min-voltage-cell'),
                        controller: _minVoltageCellController,
                        decoration: InputDecoration(
                          labelText: 'Tensão Mínima (V)',
                          border: const OutlineInputBorder(),
                          helperText:
                              'Total: ${minPackVoltage.toStringAsFixed(2)} V (${_cells ?? kV1SeriesCells} células)',
                        ),
                        keyboardType: kSettingsKeyboard,
                        inputFormatters: kSettingsFormatters,
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        key: const Key('max-voltage-cell'),
                        controller: _maxVoltageCellController,
                        decoration: InputDecoration(
                          labelText: 'Tensão Máxima (V)',
                          border: const OutlineInputBorder(),
                          helperText:
                              'Total: ${maxPackVoltage.toStringAsFixed(2)} V (${_cells ?? kV1SeriesCells} células)',
                        ),
                        keyboardType: kSettingsKeyboard,
                        inputFormatters: kSettingsFormatters,
                      ),
                    ],
                  ),
                  // Power control section
                  SettingsCard(
                    title: 'CONTROLE DE ENERGIA',
                    children: [
                      Material(
                        color: Colors.transparent,
                        child: CheckboxListTile(
                          value: _powerControlEnabled,
                          onChanged: (v) =>
                              setState(() => _powerControlEnabled = v ?? false),
                          title: const Text('Ativar Controle de Energia'),
                          subtitle: const Text(
                            'Quando ativado, a saída de energia é limitada com base na tensão da bateria, temperatura do motor e temperatura do ESC. Quando desativado, a energia total está disponível sem limitações.',
                          ),
                        ),
                      ),
                    ],
                  ),
                  // Calibration section
                  if (widget.hasVoltageSensor)
                    SettingsCard(
                      title: 'CALIBRAÇÃO',
                      children: [
                        Text(
                          'Leitura atual do sensor: ${widget.sensorVolts != null ? widget.sensorVolts!.toStringAsFixed(2) : 'Sem leitura'} V',
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          key: const Key('bms-reference'),
                          controller: _bmsReferenceController,
                          decoration: InputDecoration(
                            labelText: 'Tensão de Referência do BMS (V)',
                            border: const OutlineInputBorder(),
                            helperText:
                                'Tensão que o BMS mostra. O sistema calculará o fator de correção automaticamente.',
                          ),
                          keyboardType: kSettingsKeyboard,
                          inputFormatters: kSettingsFormatters,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          'Divisor de Tensão Atual: '
                          '${widget.config?.voltageDividerRatio.toStringAsFixed(2) ?? '--'}'
                          '${widget.defaultDividerRatio == null || widget.config == null ? '' : _atDefault ? ' (padrão)' : ' (calibrado)'}',
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                        if (computedRatio != null && calibrationValid) ...[
                          const SizedBox(height: 4),
                          Text(
                            'Novo Divisor: ${computedRatio.toStringAsFixed(2)}',
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.primary,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        OutlinedButton(
                          key: const Key('calibrate'),
                          onPressed: canWriteGroup && calibrationValid
                              ? _applyCalibration
                              : null,
                          child: const Text('Aplicar calibração'),
                        ),
                        if (widget.defaultDividerRatio != null) ...[
                          const SizedBox(height: 8),
                          OutlinedButton(
                            key: const Key('restore-divider'),
                            onPressed: canWriteGroup && !_atDefault
                                ? _confirmRestoreDivider
                                : null,
                            child: Text(
                              'Restaurar padrão (${widget.defaultDividerRatio!.toStringAsFixed(2)})',
                            ),
                          ),
                        ],
                      ],
                    ),
                ],
              ),
            ),
          ),
          _SaveFooter(
            messages: messages,
            child: FilledButton(
              key: const Key('save-power'),
              onPressed: saveDisabled ? null : _savePower,
              child: const Text('Salvar'),
            ),
          ),
        ],
      ),
    );
  }
}

/// The one action that writes to the aircraft, anchored where the thumb is,
/// with whatever is stopping it directly above.
///
/// It used to be a small pill in the middle of the page with a screenful of
/// nothing under it, carrying the same weight as the disclosure toggle two
/// lines up.
class _SaveFooter extends StatelessWidget {
  const _SaveFooter({required this.messages, required this.child});

  final List<String> messages;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        border: Border(
          top: BorderSide(color: theme.colorScheme.outlineVariant),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final m in messages)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                m,
                style: TextStyle(color: theme.colorScheme.error, fontSize: 12),
              ),
            ),
          child,
        ],
      ),
    );
  }
}

"""Single source of runtime, retry and PCM policy for all CaptionVox consumers."""
import json
import math
import os
from pathlib import Path

CODE_ROOT = Path(__file__).resolve().parents[3]
ROOT = Path(os.environ.get('SZEPT_DATA_ROOT', CODE_ROOT)).expanduser().resolve()


def configuration_root(data_root=ROOT):
    """Bundled policy is immutable; user settings and documents stay outside the app."""
    return CODE_ROOT if Path(data_root).resolve() == ROOT else Path(data_root)


class RuntimeSettings:
    def __init__(self, root=ROOT):
        self.root = Path(root)
        self.code_root = configuration_root(self.root)
        self.values = json.loads((self.code_root / 'config/runtime.json').read_text())
        expected = {'live_model':'gpt-live-1-codex',
                    'sample_rate':24000,'live_protocol':'v3'}
        if any(self.values.get(k) != v for k,v in expected.items()):
            raise ValueError('Unsupported Live pipeline configuration')
        for key in ['startup_seconds','startup_cleanup_seconds','startup_episode_seconds',
                    'preflight_seconds','rpc_seconds','stop_seconds','maximum_input_seconds','maximum_input_age_seconds',
                    'maximum_original_audio_seconds','frame_ms','receipt_seconds','drain_max_seconds']:
            value=self.values[key]
            if isinstance(value,bool) or not isinstance(value,(int,float)) or not math.isfinite(value) or value<=0:
                raise ValueError('Invalid runtime budget: '+key)
        if type(self.values['maximum_startup_attempts']) is not int or self.values['maximum_startup_attempts'] != 3 or len(self.values['startup_backoff_seconds']) != 2:
            raise ValueError('Live startup requires three bounded attempts')

    def effective_live(self):
        from .app_settings import AppSettingsStore
        from captionvox_shared.domain.transcript import EFFORT, TIER
        selection = AppSettingsStore(self.root).read()
        v=self.values
        return {'model':selection['liveModel'],'voice':selection['liveVoice'],'voiceStyle':selection['voiceStyle'],'realtimeProtocol':v['live_protocol'],
            'inputSampleRate':v['sample_rate'],'inputEncoding':'monoFloat32',
            'frameMilliseconds':v['frame_ms'],
            'maximumPendingAudioSeconds':v['maximum_input_seconds'],
            'maximumInputAgeSeconds':v['maximum_input_age_seconds'],
            'maximumOriginalAudioSeconds':v['maximum_original_audio_seconds'],
            'maximumStartupAttempts':v['maximum_startup_attempts'],
            'startupEpisodeSeconds':v['startup_episode_seconds'],
            'startupAttemptSeconds':v['startup_seconds'],'startupCleanupSeconds':v['startup_cleanup_seconds'],
            'preflightSeconds':v['preflight_seconds'],'stopTimeoutSeconds':v['stop_seconds'],
            'correctionModel':selection['textModel'],'correctionEffort':EFFORT,
            'correctionTier':TIER}

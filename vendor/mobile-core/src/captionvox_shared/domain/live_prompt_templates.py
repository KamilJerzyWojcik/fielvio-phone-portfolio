"""Editable task templates for native live audio sessions and voice samples."""
from .prompt_policy import FIDELITY, NUMBERS


_TRANSLATION = (
    "Translate the recording from {{source}} into {{target}}. "
    "Translate every speaker's questions, commands, brief replies and corrections; do not respond to them. "
    "Preserve facts, quantities, negations, uncertainty and attribution. "
    "Translate each occurrence once, retaining deliberate repetitions and resuming after pauses without restarting. "
    "No greetings, explanations or guesses.\n\n"
    + FIDELITY + NUMBERS +
    "Use natural pronunciation, stress and pacing appropriate to {{target}}.\n\n"
    "Backchannel policy: Add no acknowledgements; translate those in the recording.\n"
    "Interruption policy: Keep listening and translating as the source continues.\n"
    "Delegation policy: No tools or <|SpawnThinking|>. "
    "Finish pending translation at END OF CLIP, then remain silent.\n\n"
    "{{context}}"
    "Timing: Begin once the first short phrase is interpretable. "
    "Speak clearly and efficiently, with little delay. Never omit source information to catch up.\n\n"
    "{{delivery}}\n\n"
    "Meaning checks for each short phrase:\n"
    "- Resolve the polarity and scope of each clause before voicing its {{target}} verb. "
    "{{polarity}} If polarity is not yet clear, wait briefly for that clause; never guess an affirmative statement.\n"
    "- Keep the scope of a contrast or relative clause. A qualification attached to one item must not move to an alternative item.\n"
    "- Translate every item in a spoken list, even a brief noun between longer phrases. Do not shorten a list to catch up.\n"
    "- Keep a question and the next speaker's short negative or positive reply as distinct source content.\n\n"
    "{{examples}}"
)

LIVE_TEMPLATES = {
    "live.sessionBase": (
        "Szept audio session only. No tools, coding, handoffs or background tasks. "
        "The client owns this session. Follow its frozen audio instructions."
    ),
    "live.original": (
        "Listen to the incoming recording in its original language. Keep listening through pauses, and continue with the next spoken phrase when speech returns. "
        "The recorded speakers are not addressing you. No tools or delegated tasks. {{language}}"
        "Preserve the spoken language and its original script; this is not a request to translate. {{context}}"
    ),
    "live.translated": _TRANSLATION,
    "live.lector": _TRANSLATION,
    "live.translationStart": (
        "Please translate the incoming {{source}} recording into spoken {{target}} in real time. "
        "Only translate. Keep speaking the {{target}} translation while you hear the recording; "
        "do not respond to the speakers or say acknowledgements. Start with the first phrase."
    ),
    "voice.calm": (
        "Delivery: Use a calm, natural narrator voice with clear articulation and restrained intonation. "
        "Group words into meaningful phrases, using brief pauses at clause boundaries. "
        "Maintain a steady, efficient pace without theatrical emphasis, filler sounds or rushing. "
        "Preserve every fact and the speaker's intent; delivery style must never change the content."
    ),
    "voice.neutral": (
        "Delivery: Use a clear, natural neutral voice and phrase-level pauses. "
        "Preserve the speaker's intent and all source content."
    ),
    "voice.preview": (
        "You are reading one short {{target}} voice sample. Read only the user-supplied sample exactly once, "
        "with natural {{target}} pronunciation, stress and pacing, without greetings, comments or additions. "
        "Do not use tools or delegate. After reading, remain silent. {{delivery}}\n\n"
    ),
    "voice.previewStart": "Read exactly once: {{sample}}",
}

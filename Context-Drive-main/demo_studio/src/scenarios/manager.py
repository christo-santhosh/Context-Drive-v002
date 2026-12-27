"""Manages scenario categorization and manual timestamped event markers as local JSON."""

from __future__ import annotations

from dataclasses import asdict, dataclass, field
import json
from pathlib import Path
import re


SCENARIO_TAXONOMY: dict[str, list[str]] = {
    "Traffic": [
        "Vehicle approaching",
        "Lead vehicle braking",
        "Adjacent-lane passing",
        "Pedestrian crossing",
        "Mixed traffic",
    ],
    "Road hazards": [
        "Pothole",
        "Speed breaker",
        "Longitudinal crack",
        "Transverse crack",
        "Alligator crack",
    ],
    "Mixed scenarios": [
        "Traffic + road damage",
        "Busy urban road",
        "Multiple simultaneous hazards",
    ],
    "Negative scenarios": [
        "Empty road",
        "Distant vehicles",
        "Harmless passing traffic",
        "No visible road hazards",
    ],
}


@dataclass
class ScenarioMarker:
    timestamp_sec: float
    description: str


@dataclass
class VideoScenarioMetadata:
    video_filename: str
    category: str = "Traffic"
    subcategory: str = "Vehicle approaching"
    notes: str = ""
    markers: list[ScenarioMarker] = field(default_factory=list)

    def to_dict(self) -> dict:
        return {
            "version": 1,
            "video_filename": self.video_filename,
            "category": self.category,
            "subcategory": self.subcategory,
            "notes": self.notes,
            "markers": [asdict(m) for m in sorted(self.markers, key=lambda x: x.timestamp_sec)],
        }

    @classmethod
    def from_dict(cls, raw: dict, default_filename: str = "") -> "VideoScenarioMetadata":
        raw_markers = raw.get("markers", [])
        markers: list[ScenarioMarker] = []
        if isinstance(raw_markers, list):
            for m in raw_markers:
                if isinstance(m, dict):
                    markers.append(
                        ScenarioMarker(
                            timestamp_sec=float(m.get("timestamp_sec", 0.0)),
                            description=str(m.get("description", "")).strip(),
                        )
                    )
        return cls(
            video_filename=str(raw.get("video_filename", default_filename)),
            category=str(raw.get("category", "Traffic")),
            subcategory=str(raw.get("subcategory", "Vehicle approaching")),
            notes=str(raw.get("notes", "")),
            markers=markers,
        )


class ScenarioMetadataManager:
    """Stores per-video scenario tags and manual event markers in `scenarios/metadata/`."""

    def __init__(self, metadata_dir: Path) -> None:
        self.metadata_dir = metadata_dir
        self.metadata_dir.mkdir(parents=True, exist_ok=True)

    def metadata_path_for(self, video_filename: str) -> Path:
        safe = re.sub(r"[^A-Za-z0-9._-]+", "_", Path(video_filename).stem).strip("_") or "clip"
        return self.metadata_dir / f"{safe}.scenario.json"

    def load_for_video(self, video_filename: str) -> VideoScenarioMetadata:
        path = self.metadata_path_for(video_filename)
        if not path.is_file():
            return VideoScenarioMetadata(video_filename=video_filename)
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
            if not isinstance(raw, dict):
                return VideoScenarioMetadata(video_filename=video_filename)
            return VideoScenarioMetadata.from_dict(raw, default_filename=video_filename)
        except Exception:
            return VideoScenarioMetadata(video_filename=video_filename)

    def save(self, metadata: VideoScenarioMetadata) -> Path:
        self.metadata_dir.mkdir(parents=True, exist_ok=True)
        path = self.metadata_path_for(metadata.video_filename)
        path.write_text(json.dumps(metadata.to_dict(), indent=2), encoding="utf-8")
        return path

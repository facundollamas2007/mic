"""What counts as one day for the person: it ends when they go to sleep, not at midnight."""

from dataclasses import dataclass
from datetime import UTC, date, datetime, time, timedelta
from zoneinfo import ZoneInfo


@dataclass(frozen=True, slots=True)
class Calendar:
    zone: ZoneInfo
    # Before this hour it is still the day before, so a late night is not split in two.
    starts_at: int

    def day_of(self, moment: datetime) -> date:
        return (moment.astimezone(self.zone) - timedelta(hours=self.starts_at)).date()

    def bounds(self, day: date) -> tuple[datetime, datetime]:
        """In UTC. The end belongs to the next day."""
        start, end = (
            datetime.combine(d, time(self.starts_at), self.zone).astimezone(UTC)
            for d in (day, day + timedelta(days=1))
        )
        return start, end

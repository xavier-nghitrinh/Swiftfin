import json
import logging
import random
from typing import Dict, Any, List, Optional
from backend.database import get_db
from backend.user_service import UserService

logger = logging.getLogger("mytube.movies")

class MoviesService:
    @staticmethod
    def _row_to_dict(row, progress: Optional[Dict[str, Any]]) -> Dict[str, Any]:
        d = dict(row)
        if isinstance(d.get("genres"), str):
            try:
                d["genres"] = json.loads(d["genres"])
            except Exception:
                d["genres"] = []
        d.update(UserService.progress_fields(progress))
        d["media_type"] = "movie"
        duration = float(d.get("duration") or 0)
        pos = float(d.get("playback_position") or 0)
        d["progress_percent"] = round((pos / duration * 100), 1) if duration > 0 else 0
        return d

    @classmethod
    def get_movies_home(cls, user_id: str, filter_type: str = "all") -> Dict[str, Any]:
        """Fetch Netflix/Prime style homepage payload for Movies, with the user's watch state.

        With filter_type="unwatched", watched movies are left out of every browse shelf and the hero banner.
        """
        with get_db() as conn:
            cursor = conn.cursor()
            progress = UserService.get_progress_map(cursor, user_id, "movie")

            # 1. All Available Movies (for browsing and genre grouping)
            cursor.execute("""
                SELECT * FROM movies
                WHERE file_status = 'available'
                ORDER BY title ASC
            """)
            all_movies = [cls._row_to_dict(r, progress.get(r["movie_id"])) for r in cursor.fetchall()]
            browse_movies = [m for m in all_movies if not m["watched"]] if filter_type == "unwatched" else all_movies
            browse_ids = {m["movie_id"] for m in browse_movies}

            # 2. Continue Watching (in progress for this user, unwatched)
            in_progress = [m for m in all_movies if not m["watched"] and m["playback_position"] > 15]
            in_progress.sort(key=lambda m: progress[m["movie_id"]]["updated_at"], reverse=True)
            continue_watching = in_progress[:15]

            # 3. Recently Added (filtered in Python so the 20 slots are filled after watched movies are removed)
            cursor.execute("""
                SELECT * FROM movies
                WHERE file_status = 'available'
                ORDER BY created_at DESC, release_year DESC
            """)
            recently_added = [cls._row_to_dict(r, progress.get(r["movie_id"])) for r in cursor.fetchall()]
            recently_added = [m for m in recently_added if m["movie_id"] in browse_ids][:20]

            # 4. Group by genres and pick 5 random genres
            genre_map: Dict[str, List[Dict[str, Any]]] = {}
            for m in browse_movies:
                for g in m.get("genres", []):
                    if g:
                        genre_map.setdefault(g, []).append(m)

            all_genres = list(genre_map.keys())
            sampled_genres = random.sample(all_genres, min(5, len(all_genres)))

            genre_shelves = []
            for g in sampled_genres:
                movies_in_g = list(genre_map[g])
                random.shuffle(movies_in_g)
                genre_shelves.append({
                    "genre": g,
                    "movies": movies_in_g[:15]
                })

            # 5. Featured / Hero movie banner: a random pick on every visit
            featured = None
            candidates = [m for m in browse_movies if m.get("backdrop_url")]
            if candidates:
                featured = random.choice(candidates)
            elif browse_movies:
                featured = random.choice(browse_movies)

            return {
                "featured": featured,
                "continue_watching": continue_watching,
                "recently_added": recently_added,
                "genres": genre_shelves,
                "all_movies": browse_movies,
                "total_movies": len(all_movies)
            }

    @classmethod
    def search_movies(cls, user_id: str, query: str, limit: int = 50) -> List[Dict[str, Any]]:
        """Available movies whose title contains the query, with the user's watch state."""
        if not query.strip():
            return []
        with get_db() as conn:
            cursor = conn.cursor()
            progress = UserService.get_progress_map(cursor, user_id, "movie")
            cursor.execute("""
                SELECT * FROM movies
                WHERE file_status = 'available' AND title LIKE ?
                ORDER BY title ASC
                LIMIT ?
            """, (f"%{query.strip()}%", limit))
            return [cls._row_to_dict(r, progress.get(r["movie_id"])) for r in cursor.fetchall()]

    @classmethod
    def get_movie_detail(cls, movie_id: str, user_id: str) -> Optional[Dict[str, Any]]:
        """Fetch full movie details and related recommendations."""
        with get_db() as conn:
            cursor = conn.cursor()
            cursor.execute("SELECT * FROM movies WHERE movie_id = ?", (movie_id,))
            row = cursor.fetchone()
            if not row:
                return None

            progress = UserService.get_progress_map(cursor, user_id, "movie")
            movie = cls._row_to_dict(row, progress.get(movie_id))

            # Recommendations based on same genres
            cursor.execute("SELECT * FROM movies WHERE movie_id != ? AND file_status = 'available'", (movie_id,))
            other_rows = [cls._row_to_dict(r, progress.get(r["movie_id"])) for r in cursor.fetchall()]

            my_genres = set(movie.get("genres", []))
            related = []
            for other in other_rows:
                common = len(my_genres.intersection(set(other.get("genres", []))))
                related.append((common, other))

            related.sort(key=lambda x: (x[0], x[1].get("community_rating") or 0), reverse=True)
            movie["recommendations"] = [item[1] for item in related[:8]]

            return movie

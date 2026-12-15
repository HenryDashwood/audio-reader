"""Track which page extractions have been checked for missing sections."""

import sqlalchemy as sa
from alembic import op

revision = "b2ea7a548d13"
down_revision = "9ac021e3f821"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("episodes", sa.Column("article_extraction_version", sa.Integer(), nullable=True))


def downgrade():
    op.drop_column("episodes", "article_extraction_version")

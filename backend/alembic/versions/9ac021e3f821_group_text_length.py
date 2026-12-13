"""Cache the length used to choose between duplicate articles."""

import sqlalchemy as sa
from alembic import op

revision = "9ac021e3f821"
down_revision = "e62db49448fa"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("episodes", sa.Column("group_text_length", sa.Integer(), nullable=True))


def downgrade():
    op.drop_column("episodes", "group_text_length")

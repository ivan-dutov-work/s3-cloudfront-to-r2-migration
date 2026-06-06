import matplotlib.pyplot as plt
import numpy as np

# Data
scenarios = ['Low Traffic\n(50GB/mo)', 'Medium Traffic\n(500GB/mo)', '500GB Spike\n(One-time)']
aws_costs = [54, 520, 42.50]
cf_costs = [0, 0, 0]

# Colors
aws_color = '#FF9900'  # AWS Orange
cf_color = '#F38020'   # Cloudflare Orange
bg_color = '#FFFFFF'
text_color = '#333333'

x = np.arange(len(scenarios))
width = 0.35

fig, ax = plt.subplots(figsize=(10, 6))

rects1 = ax.bar(x - width/2, aws_costs, width, label='AWS (S3 + CloudFront)', color=aws_color, edgecolor='white', linewidth=1)
rects2 = ax.bar(x + width/2, cf_costs, width, label='Cloudflare (R2 + CDN)', color=cf_color, edgecolor='white', linewidth=1)

# Add some text for labels, title and custom x-axis tick labels, etc.
ax.set_ylabel('Cost (USD)', fontsize=12, fontweight='bold', color=text_color)
ax.set_title('Cost Comparison: AWS vs. Cloudflare R2', fontsize=16, fontweight='bold', pad=20, color=text_color)
ax.set_xticks(x)
ax.set_xticklabels(scenarios, fontsize=11, color=text_color)
ax.legend(frameon=False, loc='upper left', fontsize=11)

# Style the grid
ax.yaxis.grid(True, linestyle='--', alpha=0.7)
ax.set_axisbelow(True)
ax.spines['top'].set_visible(False)
ax.spines['right'].set_visible(False)
ax.spines['left'].set_color('#cccccc')
ax.spines['bottom'].set_color('#cccccc')

# Add labels on top of bars
def autolabel(rects, is_cf=False):
    for rect in rects:
        height = rect.get_height()
        if is_cf and height == 0:
            ax.annotate('$0 (Free Tier)',
                        xy=(rect.get_x() + rect.get_width() / 2, height),
                        xytext=(0, 5),  # 3 points vertical offset
                        textcoords="offset points",
                        ha='center', va='bottom', fontweight='bold', color=cf_color)
        else:
            ax.annotate(f'${height:,.2f}',
                        xy=(rect.get_x() + rect.get_width() / 2, height),
                        xytext=(0, 3),  # 3 points vertical offset
                        textcoords="offset points",
                        ha='center', va='bottom', fontweight='bold', color=text_color)

autolabel(rects1)
autolabel(rects2, is_cf=True)

plt.tight_layout()
plt.savefig('cost_comparison_chart.png', dpi=300)
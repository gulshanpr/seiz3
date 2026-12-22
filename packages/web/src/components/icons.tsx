import type { ReactNode, SVGProps } from "react";

/** One stroke weight and one grid (16 × 16) for every icon, drawn in the text colour around it. */
function Icon({ className = "size-3", children }: { className?: string; children: ReactNode }) {
  const props: SVGProps<SVGSVGElement> = {
    viewBox: "0 0 16 16",
    fill: "none",
    stroke: "currentColor",
    strokeWidth: 1.5,
    strokeLinecap: "round",
    strokeLinejoin: "round",
    "aria-hidden": true,
  };
  return (
    <svg {...props} className={`inline-block shrink-0 ${className}`}>
      {children}
    </svg>
  );
}

type P = { className?: string };

/** Opens somewhere else (an explorer), in a new tab. */
export const ExternalIcon = ({ className }: P) => (
  <Icon className={className}>
    <path d="M7 3.5H3.5v9h9V9M9.5 3H13v3.5M13 3 7.5 8.5" />
  </Icon>
);

export const CheckIcon = ({ className }: P) => (
  <Icon className={className}>
    <path d="m3.5 8.5 3 3 6-7" />
  </Icon>
);

export const CloseIcon = ({ className }: P) => (
  <Icon className={className}>
    <path d="m4 4 8 8M12 4l-8 8" />
  </Icon>
);

export const ChevronRightIcon = ({ className }: P) => (
  <Icon className={className}>
    <path d="M6 3.5 10.5 8 6 12.5" />
  </Icon>
);

export const ArrowRightIcon = ({ className }: P) => (
  <Icon className={className}>
    <path d="M3 8h10M9 4l4 4-4 4" />
  </Icon>
);

export const ArrowLeftIcon = ({ className }: P) => (
  <Icon className={className}>
    <path d="M13 8H3M7 4 3 8l4 4" />
  </Icon>
);

export const InfoIcon = ({ className }: P) => (
  <Icon className={className}>
    <circle cx="8" cy="8" r="6" />
    <path d="M8 7.25V11M8 5h.01" />
  </Icon>
);

export const CopyIcon = ({ className }: P) => (
  <Icon className={className}>
    <rect x="5.5" y="5.5" width="7.5" height="7.5" rx="1.5" />
    <path d="M3 10.5V4a1 1 0 0 1 1-1h6.5" />
  </Icon>
);

export const WalletIcon = ({ className }: P) => (
  <Icon className={className}>
    <rect x="2" y="4" width="12" height="9" rx="1.5" />
    <path d="M2 6.5h9.5A1.5 1.5 0 0 1 13 8v0M10.5 9.5h1" />
  </Icon>
);

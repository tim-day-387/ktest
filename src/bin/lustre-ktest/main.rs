#[macro_use]
mod macros;
mod mount;
mod umount;
mod zfs;

use clap::{Parser, Subcommand, ValueEnum};
use mount::{
    mount_client, mount_mds_combined, mount_mds_combined_zfs, mount_mgs, mount_mgs_zfs, mount_oss,
    mount_oss_zfs,
};
use umount::umount_all;

const MDS_COUNT: u32 = 2;
const OST_COUNT: u32 = 2;

#[derive(Debug, Clone, Copy, PartialEq, ValueEnum)]
pub enum OsdType {
    /// In-kernel writeback cache filesystem (no block device needed)
    Wbcfs,
    /// ZFS datasets on ramdisks (pools must be pre-created by the caller)
    Zfs,
}

#[derive(Parser)]
#[command(name = "lustre-ktest")]
#[command(about = "Lustre filesystem testing utility")]
struct Cli {
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Mount Lustre filesystem components (combined MGS/MDT, two MDTs,
    /// two OSTs and a client)
    Mount {
        /// OSD backend to use for Lustre targets
        #[arg(long, value_enum, default_value_t = OsdType::Wbcfs)]
        osd: OsdType,
    },
    /// Mount a standalone MGS only
    Mgs {
        /// OSD backend to use for the MGS target
        #[arg(long, value_enum, default_value_t = OsdType::Wbcfs)]
        osd: OsdType,
    },
    /// Unmount all Lustre filesystem components
    Umount,
}

fn main() {
    let cli = Cli::parse();

    match cli.command {
        Commands::Mount { osd } => match osd {
            OsdType::Wbcfs => {
                mount_mds_combined(MDS_COUNT);
                mount_oss(OST_COUNT);
                mount_client();
            }
            OsdType::Zfs => {
                let ost_ram_offset = mount_mds_combined_zfs(MDS_COUNT);
                mount_oss_zfs(OST_COUNT, ost_ram_offset);
                mount_client();
            }
        },
        Commands::Mgs { osd } => match osd {
            OsdType::Wbcfs => mount_mgs(),
            OsdType::Zfs => mount_mgs_zfs(),
        },
        Commands::Umount => {
            umount_all();
        }
    }
}

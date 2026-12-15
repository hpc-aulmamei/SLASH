/**
 * Copyright (C) 2026 Advanced Micro Devices, Inc. All rights reserved.
 * This program is free software; you can redistribute it and/or modify it under the terms of the
 * GNU General Public License as published by the Free Software Foundation; version 2.
 *
 * This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without
 * even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU
 * General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License along with this program; if
 * not, write to the Free Software Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA
 * 02110-1301, USA.
 */

/* ethtool_ops.get_rxfh taking struct ethtool_rxfh_param (6.8) */
#include <linux/module.h>
#include <linux/ethtool.h>
#include <linux/netdevice.h>

_Static_assert(__builtin_types_compatible_p(typeof(((struct ethtool_ops *)0)->get_rxfh),
               int (*)(struct net_device *, struct ethtool_rxfh_param *)),
               "get_rxfh");

static int __init conftest_init(void)
{
    return 0;
}

static void __exit conftest_exit(void)
{
}

MODULE_LICENSE("GPL");
module_init(conftest_init);
module_exit(conftest_exit);

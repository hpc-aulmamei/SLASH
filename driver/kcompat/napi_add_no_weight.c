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

/* netif_napi_add() without the weight argument (6.1, backported by some distros) */
#include <linux/module.h>
#include <linux/netdevice.h>

static int conftest_poll(struct napi_struct *napi, int budget)
{
    return 0;
}

static int __init conftest_init(void)
{
    static struct napi_struct napi;
    struct net_device *dev = NULL;

    if (dev)
        netif_napi_add(dev, &napi, conftest_poll);
    return 0;
}

static void __exit conftest_exit(void)
{
}

MODULE_LICENSE("GPL");
module_init(conftest_init);
module_exit(conftest_exit);
